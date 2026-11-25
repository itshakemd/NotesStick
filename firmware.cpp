#include <Arduino.h>
#include <cstring>
#include <driver/i2s.h>
#include <driver/rtc_io.h>
#include <esp32-hal-bt.h>
#include <esp_bt_main.h>
#include <esp_gap_ble_api.h>
#include <esp_gatt_common_api.h>
#include <esp_gatts_api.h>
#include <esp_sleep.h>
#include <esp_system.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include "config.h"

namespace {
constexpr i2s_port_t MIC_PORT = I2S_NUM_0;
constexpr size_t CLIP_CAPACITY = SAMPLE_RATE_HZ * (MAX_RECORDING_MS / 1000) * 2;
constexpr uint16_t LOCAL_ATT_MTU = 247;
constexpr uint16_t DEFAULT_ATT_MTU = 23;
constexpr char DEVICE_NAME[] = "VoiceNote";

// NEW: power-on gate and app-driven power commands (can be moved to config.h).
constexpr uint32_t POWER_ON_HOLD_MS = 2500;      // hold this long from "off" to power on
constexpr uint32_t POWER_ACTION_DELAY_MS = 300;  // let the ATT write response go out first
constexpr uint8_t CMD_POWER_OFF = 3;
constexpr uint8_t CMD_RESTART = 4;
constexpr uint32_t POWER_CONFIRM = 0xA55A5AA5;   // guards against stray writes

enum class PowerAction { NONE, OFF, RESTART };

uint8_t *pcm = nullptr;
bool recording = false;
bool buttonHeld = false;
bool suppressPress = false;  // NEW: the press that powered the device on is not a recording
bool sleepAfterExpiry = false;
PowerAction powerAction = PowerAction::NONE;  // NEW
uint32_t powerActionAt = 0;                   // NEW
uint32_t recordingStarted = 0;
uint32_t lastActivity = 0;
uint32_t clipExpiryAnchor = 0;
uint32_t confirmedHighWater = 0;
uint32_t clipId = 0;
uint32_t pcmBytes = 0;
unsigned warmupLeft = 0;

bool check(const char *operation, esp_err_t error) {
    if (error == ESP_OK) return true;
    Serial.printf("%s: %s\n", operation, esp_err_to_name(error));
    return false;
}

uint32_t readLE32(const uint8_t *p) {
    return uint32_t(p[0]) | (uint32_t(p[1]) << 8) |
           (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}

void writeLE32(uint8_t *p, uint32_t value) {
    for (unsigned i = 0; i < 4; ++i) p[i] = uint8_t(value >> (8 * i));
}

void startRecording() {
    if (clipId != 0 || recording || !pcm) return;

    i2s_config_t cfg = {};
    cfg.mode = static_cast<i2s_mode_t>(I2S_MODE_MASTER | I2S_MODE_RX);
    cfg.sample_rate = SAMPLE_RATE_HZ;
    cfg.bits_per_sample = I2S_BITS_PER_SAMPLE_32BIT;
    cfg.channel_format = I2S_CHANNEL_FMT_ONLY_LEFT;  // ESP32-S3, mic L/R to GND
    cfg.communication_format = I2S_COMM_FORMAT_STAND_I2S;
    cfg.dma_buf_count = 6;
    cfg.dma_buf_len = 256;
    if (!check("Mic install", i2s_driver_install(MIC_PORT, &cfg, 0, nullptr))) return;

    i2s_pin_config_t pins = {};
    pins.mck_io_num = I2S_PIN_NO_CHANGE;
    pins.bck_io_num = MIC_SCK_PIN;
    pins.ws_io_num = MIC_WS_PIN;
    pins.data_out_num = I2S_PIN_NO_CHANGE;
    pins.data_in_num = MIC_DATA_PIN;
    if (!check("Mic pins", i2s_set_pin(MIC_PORT, &pins))) {
        check("Mic uninstall", i2s_driver_uninstall(MIC_PORT));
        return;
    }

    pcmBytes = 0;
    warmupLeft = MIC_WARMUP_SAMPLES;
    recordingStarted = millis();
    sleepAfterExpiry = false;
    recording = true;
    Serial.println("Recording");
}

void finishRecording() {
    recording = false;
    check("Mic uninstall", i2s_driver_uninstall(MIC_PORT));
    lastActivity = millis();
    if (pcmBytes == 0) {
        Serial.println("Recording ended: empty");
        return;
    }

    do {
        clipId = esp_random();
    } while (clipId == 0);
    clipExpiryAnchor = lastActivity;
    confirmedHighWater = 0;
    Serial.printf("Clip ready: %lu bytes\n", static_cast<unsigned long>(pcmBytes));
}

void updateButton() {
    const bool held = digitalRead(RECORD_BUTTON_PIN) == LOW;
    if (held == buttonHeld) return;
    // Verify the edge after a fixed settling delay; no millis debounce state.
    delay(BUTTON_SETTLE_MS);
    if ((digitalRead(RECORD_BUTTON_PIN) == LOW) != held) return;

    buttonHeld = held;
    lastActivity = millis();
    // NEW: the long press that powered the device on must not start a recording.
    if (suppressPress) {
        if (!held) suppressPress = false;
        return;
    }
    if (held) {
        // A held button counts as one press, even after the recording limit.
        startRecording();
    } else if (recording) {
        finishRecording();
    }
}

void captureAudio() {
    if (!recording) return;
    if (millis() - recordingStarted >= MAX_RECORDING_MS) {
        finishRecording();
        return;
    }

    static int32_t words[256];
    size_t got = 0;
    if (!check("Mic read", i2s_read(MIC_PORT, words, sizeof(words), &got, 0))) {
        finishRecording();
        return;
    }
    for (size_t i = 0; i < got / sizeof(words[0]) && pcmBytes < CLIP_CAPACITY; ++i) {
        if (warmupLeft != 0) {
            --warmupLeft;
            continue;
        }
        const int32_t sample24 = words[i] >> 8;
        const uint16_t sample16 = static_cast<uint16_t>(sample24 >> 8);
        pcm[pcmBytes++] = uint8_t(sample16);
        pcm[pcmBytes++] = uint8_t(sample16 >> 8);
    }
    if (pcmBytes == CLIP_CAPACITY) finishRecording();
}

// Bluedroid UUIDs use little-endian byte order.
#define NOTE_UUID(last) {last, 0x3a, 0xd8, 0x37, 0x26, 0x82, 0x61, 0x9f, \
                         0x7d, 0x4a, 0x96, 0xb2, 0x00, 0xa0, 0x12, 0x7d}
uint8_t serviceUuid[] = NOTE_UUID(0x00);
uint8_t infoUuid[] = NOTE_UUID(0x01);
uint8_t controlUuid[] = NOTE_UUID(0x02);
uint8_t dataUuid[] = NOTE_UUID(0x03);
#undef NOTE_UUID

enum Attribute {
    SERVICE, INFO_DECL, INFO_VALUE, CONTROL_DECL, CONTROL_VALUE,
    DATA_DECL, DATA_VALUE, DATA_CCCD, ATTRIBUTE_COUNT
};

uint16_t handles[ATTRIBUTE_COUNT] = {};
uint16_t primaryUuid = ESP_GATT_UUID_PRI_SERVICE;
uint16_t declarationUuid = ESP_GATT_UUID_CHAR_DECLARE;
uint16_t cccdUuid = ESP_GATT_UUID_CHAR_CLIENT_CONFIG;
uint8_t infoProperties = ESP_GATT_CHAR_PROP_BIT_READ;
uint8_t controlProperties = ESP_GATT_CHAR_PROP_BIT_WRITE;
uint8_t dataProperties = ESP_GATT_CHAR_PROP_BIT_INDICATE;
uint8_t infoInitial[9] = {1};
uint8_t cccdInitial[2] = {};

const esp_gatts_attr_db_t attributes[ATTRIBUTE_COUNT] = {
    {{ESP_GATT_AUTO_RSP}, {ESP_UUID_LEN_16, reinterpret_cast<uint8_t *>(&primaryUuid),
        ESP_GATT_PERM_READ, sizeof(serviceUuid), sizeof(serviceUuid), serviceUuid}},
    {{ESP_GATT_AUTO_RSP}, {ESP_UUID_LEN_16, reinterpret_cast<uint8_t *>(&declarationUuid),
        ESP_GATT_PERM_READ, 1, 1, &infoProperties}},
    {{ESP_GATT_RSP_BY_APP}, {ESP_UUID_LEN_128, infoUuid,
        ESP_GATT_PERM_READ_ENCRYPTED, 9, 9, infoInitial}},
    {{ESP_GATT_AUTO_RSP}, {ESP_UUID_LEN_16, reinterpret_cast<uint8_t *>(&declarationUuid),
        ESP_GATT_PERM_READ, 1, 1, &controlProperties}},
    {{ESP_GATT_RSP_BY_APP}, {ESP_UUID_LEN_128, controlUuid,
        ESP_GATT_PERM_WRITE_ENCRYPTED, 9, 0, nullptr}},
    {{ESP_GATT_AUTO_RSP}, {ESP_UUID_LEN_16, reinterpret_cast<uint8_t *>(&declarationUuid),
        ESP_GATT_PERM_READ, 1, 1, &dataProperties}},
    {{ESP_GATT_RSP_BY_APP}, {ESP_UUID_LEN_128, dataUuid, 0, LOCAL_ATT_MTU - 3, 0, nullptr}},
    {{ESP_GATT_RSP_BY_APP}, {ESP_UUID_LEN_16, reinterpret_cast<uint8_t *>(&cccdUuid),
        ESP_GATT_PERM_READ_ENCRYPTED | ESP_GATT_PERM_WRITE_ENCRYPTED, 2, 2, cccdInitial}},
};

esp_ble_adv_params_t advertising = {};
esp_ble_adv_data_t advertisement = {};
esp_ble_adv_data_t scanResponse = {};
bool advertisementReady = false;
bool scanResponseReady = false;

// Callbacks hand off only metadata and short control messages, never PCM.
struct GattEvent {
    esp_gatts_cb_event_t kind;
    esp_gatt_if_t iface;
    uint16_t conn;
    uint16_t handle;
    uint16_t offset;
    uint16_t length;
    uint32_t transaction;
    esp_gatt_status_t status;
    bool flag;
    uint8_t bytes[9];
};

QueueHandle_t gattEvents = nullptr;
bool connected = false;
bool subscribed = false;
bool congested = false;
bool transferActive = false;
bool indicationPending = false;
esp_gatt_if_t linkInterface = ESP_GATT_IF_NONE;
uint16_t linkConnection = 0;
uint16_t linkMtu = DEFAULT_ATT_MTU;
uint32_t nextOffset = 0;
uint16_t pendingBytes = 0;

void startAdvertising() {
    check("BLE advertise", esp_ble_gap_start_advertising(&advertising));
}

void onGap(esp_gap_ble_cb_event_t event, esp_ble_gap_cb_param_t *p) {
    switch (event) {
        case ESP_GAP_BLE_ADV_DATA_SET_COMPLETE_EVT:
            advertisementReady = p->adv_data_cmpl.status == ESP_BT_STATUS_SUCCESS;
            if (!advertisementReady) Serial.println("BLE advertisement config failed");
            if (advertisementReady && scanResponseReady) startAdvertising();
            break;
        case ESP_GAP_BLE_SCAN_RSP_DATA_SET_COMPLETE_EVT:
            scanResponseReady = p->scan_rsp_data_cmpl.status == ESP_BT_STATUS_SUCCESS;
            if (!scanResponseReady) Serial.println("BLE scan response config failed");
            if (advertisementReady && scanResponseReady) startAdvertising();
            break;
        case ESP_GAP_BLE_ADV_START_COMPLETE_EVT:
            Serial.println(p->adv_start_cmpl.status == ESP_BT_STATUS_SUCCESS
                           ? "BLE advertising" : "BLE advertising failed");
            break;
        case ESP_GAP_BLE_SEC_REQ_EVT:
            check("BLE security response", esp_ble_gap_security_rsp(p->ble_security.ble_req.bd_addr, true));
            break;
        case ESP_GAP_BLE_AUTH_CMPL_EVT:
            Serial.println(p->ble_security.auth_cmpl.success
                           ? "BLE security established" : "BLE security failed");
            break;
        default:
            break;
    }
}

void onGatt(esp_gatts_cb_event_t event, esp_gatt_if_t iface, esp_ble_gatts_cb_param_t *p) {
    GattEvent item = {};
    item.kind = event;
    item.iface = iface;

    switch (event) {
        case ESP_GATTS_REG_EVT:
            if (p->reg.status != ESP_GATT_OK) {
                Serial.println("BLE service registration failed");
                return;
            }
            check("BLE attribute table",
                  esp_ble_gatts_create_attr_tab(attributes, iface, ATTRIBUTE_COUNT, 0));
            return;
        case ESP_GATTS_CREAT_ATTR_TAB_EVT:
            if (p->add_attr_tab.status != ESP_GATT_OK || p->add_attr_tab.num_handle != ATTRIBUTE_COUNT) {
                Serial.println("BLE attribute table failed");
                return;
            }
            memcpy(handles, p->add_attr_tab.handles, sizeof(handles));
            check("BLE service start", esp_ble_gatts_start_service(handles[SERVICE]));
            return;
        case ESP_GATTS_START_EVT:
            if (p->start.status != ESP_GATT_OK) {
                Serial.println("BLE service start failed");
                return;
            }
            check("BLE advertisement data", esp_ble_gap_config_adv_data(&advertisement));
            check("BLE scan response data", esp_ble_gap_config_adv_data(&scanResponse));
            return;
        case ESP_GATTS_CONNECT_EVT:
            item.conn = p->connect.conn_id;
            check("BLE request encryption", esp_ble_set_encryption(p->connect.remote_bda, ESP_BLE_SEC_ENCRYPT));
            break;
        case ESP_GATTS_DISCONNECT_EVT:
            item.conn = p->disconnect.conn_id;
            break;
        case ESP_GATTS_MTU_EVT:
            item.conn = p->mtu.conn_id;
            item.length = p->mtu.mtu;
            break;
        case ESP_GATTS_CONGEST_EVT:
            item.conn = p->congest.conn_id;
            item.flag = p->congest.congested;
            break;
        case ESP_GATTS_READ_EVT:
            item.conn = p->read.conn_id;
            item.handle = p->read.handle;
            item.offset = p->read.offset;
            item.transaction = p->read.trans_id;
            break;
        case ESP_GATTS_WRITE_EVT:
            if (!p->write.need_rsp) return;  // Control accepts Write Requests, not Write Commands.
            item.conn = p->write.conn_id;
            item.handle = p->write.handle;
            item.offset = p->write.offset;
            item.length = p->write.len;
            item.transaction = p->write.trans_id;
            item.flag = p->write.is_prep;
            if (item.length && item.length <= sizeof(item.bytes)) {
                memcpy(item.bytes, p->write.value, item.length);
            }
            break;
        case ESP_GATTS_EXEC_WRITE_EVT:
            item.conn = p->exec_write.conn_id;
            item.transaction = p->exec_write.trans_id;
            break;
        case ESP_GATTS_CONF_EVT:
            item.conn = p->conf.conn_id;
            item.handle = p->conf.handle;
            item.status = p->conf.status;
            break;
        default:
            return;
    }
    xQueueSend(gattEvents, &item, portMAX_DELAY);
}

bool setupBle() {
    gattEvents = xQueueCreate(32, sizeof(GattEvent));
    if (!gattEvents) {
        Serial.println("BLE event queue allocation failed");
        return false;
    }
    if (!btStart()) {
        Serial.println("BLE controller start failed");
        return false;
    }
    if (!check("BLE host init", esp_bluedroid_init()) ||
        !check("BLE host enable", esp_bluedroid_enable()) ||
        !check("BLE GAP callback", esp_ble_gap_register_callback(onGap)) ||
        !check("BLE GATT callback", esp_ble_gatts_register_callback(onGatt))) return false;

    // Secure Connections Just Works with bonding: encryption, not MITM protection.
    uint8_t auth = ESP_LE_AUTH_REQ_SC_BOND;
    uint8_t io = ESP_IO_CAP_NONE;
    uint8_t keySize = 16;
    uint8_t keys = ESP_BLE_ENC_KEY_MASK | ESP_BLE_ID_KEY_MASK;
    if (!check("BLE auth mode", esp_ble_gap_set_security_param(ESP_BLE_SM_AUTHEN_REQ_MODE, &auth, sizeof(auth))) ||
        !check("BLE IO capability", esp_ble_gap_set_security_param(ESP_BLE_SM_IOCAP_MODE, &io, sizeof(io))) ||
        !check("BLE key size", esp_ble_gap_set_security_param(ESP_BLE_SM_MAX_KEY_SIZE, &keySize, sizeof(keySize))) ||
        !check("BLE initiator keys", esp_ble_gap_set_security_param(ESP_BLE_SM_SET_INIT_KEY, &keys, sizeof(keys))) ||
        !check("BLE responder keys", esp_ble_gap_set_security_param(ESP_BLE_SM_SET_RSP_KEY, &keys, sizeof(keys))) ||
        !check("BLE device name", esp_ble_gap_set_device_name(DEVICE_NAME)) ||
        !check("BLE local MTU", esp_ble_gatt_set_local_mtu(LOCAL_ATT_MTU))) return false;

    advertisement.flag = ESP_BLE_ADV_FLAG_GEN_DISC | ESP_BLE_ADV_FLAG_BREDR_NOT_SPT;
    advertisement.service_uuid_len = sizeof(serviceUuid);
    advertisement.p_service_uuid = serviceUuid;
    scanResponse.set_scan_rsp = true;
    scanResponse.include_name = true;

    advertising.adv_int_min = 0x40;
    advertising.adv_int_max = 0x80;
    advertising.adv_type = ADV_TYPE_IND;
    advertising.own_addr_type = BLE_ADDR_TYPE_PUBLIC;
    advertising.channel_map = ADV_CHNL_ALL;
    advertising.adv_filter_policy = ADV_FILTER_ALLOW_SCAN_ANY_CON_ANY;
    return check("BLE GATT app", esp_ble_gatts_app_register(0));
}

void dropClip(const char *state) {
    transferActive = false;
    // Keep the pending indication gate, but don't credit its confirmation to another clip.
    pendingBytes = 0;
    Serial.printf("%s: %lu bytes\n", state, static_cast<unsigned long>(pcmBytes));
    clipId = 0;
    pcmBytes = 0;
}

void respond(const GattEvent &e, esp_gatt_status_t status, esp_gatt_rsp_t *response = nullptr) {
    check("BLE GATT response", esp_ble_gatts_send_response(e.iface, e.conn, e.transaction, status, response));
}

void handleRead(const GattEvent &e) {
    uint8_t value[9] = {};
    uint16_t length;
    if (e.handle == handles[INFO_VALUE]) {
        value[0] = 1;
        writeLE32(value + 1, clipId);
        // Do not expose the length of a recording that hasn't completed.
        writeLE32(value + 5, clipId ? pcmBytes : 0);
        length = sizeof(value);
    } else if (e.handle == handles[DATA_CCCD]) {
        value[0] = subscribed ? 2 : 0;
        length = 2;
    } else {
        respond(e, ESP_GATT_READ_NOT_PERMIT);
        return;
    }

    if (e.offset > length) {
        respond(e, ESP_GATT_INVALID_OFFSET);
        return;
    }
    esp_gatt_rsp_t response = {};
    response.attr_value.handle = e.handle;
    response.attr_value.offset = e.offset;
    response.attr_value.len = length - e.offset;
    memcpy(response.attr_value.value, value + e.offset, response.attr_value.len);
    lastActivity = millis();
    respond(e, ESP_GATT_OK, &response);
}

esp_gatt_status_t handleWrite(const GattEvent &e) {
    // ATT application errors: stale/no clip, subscribe first, indication pending,
    // bad command, busy (recording or clip not yet transferred).
    constexpr auto wrongClip = static_cast<esp_gatt_status_t>(0x80);
    constexpr auto notSubscribed = static_cast<esp_gatt_status_t>(0x81);
    constexpr auto pending = static_cast<esp_gatt_status_t>(0x82);
    constexpr auto badCommand = static_cast<esp_gatt_status_t>(0x83);
    constexpr auto busy = static_cast<esp_gatt_status_t>(0x84);
    if (e.flag) return ESP_GATT_REQ_NOT_SUPPORTED;
    if (e.offset) return ESP_GATT_INVALID_OFFSET;

    if (e.handle == handles[DATA_CCCD]) {
        if (e.length != 2) return ESP_GATT_INVALID_ATTR_LEN;
        if (e.bytes[1] != 0 || (e.bytes[0] != 0 && e.bytes[0] != 2)) return badCommand;
        subscribed = e.bytes[0] == 2;
        if (!subscribed) transferActive = false;
        return ESP_GATT_OK;
    }
    if (e.handle != handles[CONTROL_VALUE]) return ESP_GATT_WRITE_NOT_PERMIT;
    if (e.length != 9) return ESP_GATT_INVALID_ATTR_LEN;

    // NEW: power commands don't refer to a clip, so they are handled before the clip check.
    const uint8_t command = e.bytes[0];
    if (command == CMD_POWER_OFF || command == CMD_RESTART) {
        if (readLE32(e.bytes + 5) != POWER_CONFIRM) return badCommand;
        if (recording || clipId) return busy;  // finish and acknowledge the clip first
        powerAction = command == CMD_POWER_OFF ? PowerAction::OFF : PowerAction::RESTART;
        powerActionAt = millis() + POWER_ACTION_DELAY_MS;
        return ESP_GATT_OK;
    }

    if (!clipId || readLE32(e.bytes + 1) != clipId) return wrongClip;

    const uint32_t argument = readLE32(e.bytes + 5);
    switch (command) {
        case 1:
            if (!subscribed) return notSubscribed;
            if (argument > pcmBytes || (argument & 1U)) return ESP_GATT_INVALID_OFFSET;
            if (indicationPending) return pending;
            nextOffset = argument;
            transferActive = nextOffset < pcmBytes;
            Serial.printf("Transfer offset: %lu bytes\n", static_cast<unsigned long>(nextOffset));
            return ESP_GATT_OK;
        case 2:
            if (argument != pcmBytes) return badCommand;
            // A client may acknowledge after reconnecting if it already has the whole clip.
            dropClip("Clip acknowledged");
            return ESP_GATT_OK;
        default:
            return badCommand;
    }
}

void processGattEvents() {
    if (!gattEvents) return;
    GattEvent e;
    for (unsigned i = 0; i < 8 && xQueueReceive(gattEvents, &e, 0) == pdTRUE; ++i) {
        if (e.kind == ESP_GATTS_CONNECT_EVT) {
            connected = true;
            linkInterface = e.iface;
            linkConnection = e.conn;
            linkMtu = DEFAULT_ATT_MTU;
            // Subscribe on each connection before issuing Start/Resume.
            subscribed = congested = transferActive = indicationPending = false;
            lastActivity = millis();
            Serial.println("BLE connected");
            continue;
        }
        if (!connected || e.conn != linkConnection || e.iface != linkInterface) continue;

        switch (e.kind) {
            case ESP_GATTS_DISCONNECT_EVT:
                connected = subscribed = congested = transferActive = indicationPending = false;
                lastActivity = millis();
                Serial.println("BLE disconnected");
                startAdvertising();
                break;
            case ESP_GATTS_MTU_EVT:
                linkMtu = constrain(e.length, DEFAULT_ATT_MTU, LOCAL_ATT_MTU);
                break;
            case ESP_GATTS_CONGEST_EVT:
                congested = e.flag;
                break;
            case ESP_GATTS_READ_EVT:
                handleRead(e);
                break;
            case ESP_GATTS_WRITE_EVT: {
                const esp_gatt_status_t status = handleWrite(e);
                if (status == ESP_GATT_OK) lastActivity = millis();
                respond(e, status);
                break;
            }
            case ESP_GATTS_EXEC_WRITE_EVT:
                respond(e, ESP_GATT_REQ_NOT_SUPPORTED);
                break;
            case ESP_GATTS_CONF_EVT:
                if (!indicationPending || e.handle != handles[DATA_VALUE]) break;
                indicationPending = false;
                if (e.status != ESP_GATT_OK) {
                    transferActive = false;
                    Serial.printf("BLE indication failed: %u\n", unsigned(e.status));
                } else {
                    const uint32_t confirmedEnd = nextOffset + pendingBytes;
                    // Resume and rewind can move nextOffset, but only a confirmation
                    // beyond the clip's previous high-water mark extends its lifetime.
                    if (clipId && pendingBytes && confirmedEnd > confirmedHighWater) {
                        confirmedHighWater = confirmedEnd;
                        clipExpiryAnchor = millis();
                    }
                    if (!transferActive) break;
                    nextOffset = confirmedEnd;
                    if (nextOffset == pcmBytes) {
                        transferActive = false;
                        Serial.printf("Transfer confirmed: %lu bytes; awaiting acknowledgement\n",
                                      static_cast<unsigned long>(nextOffset));
                    }
                }
                break;
            default:
                break;
        }
    }
}

void sendNextIndication() {
    if (!connected || !subscribed || !clipId || !transferActive ||
        indicationPending || congested) return;

    static uint8_t packet[LOCAL_ATT_MTU - 3];
    const uint16_t maxPayload = (linkMtu - 7) & ~1U;
    const uint32_t remaining = pcmBytes - nextOffset;
    const uint16_t count = remaining < maxPayload ? remaining : maxPayload;
    if (!count) return;

    writeLE32(packet, nextOffset);
    memcpy(packet + 4, pcm + nextOffset, count);
    if (check("BLE indication send", esp_ble_gatts_send_indicate(
            linkInterface, linkConnection, handles[DATA_VALUE], count + 4, packet, true))) {
        pendingBytes = count;
        indicationPending = true;
    } else {
        transferActive = false;  // Keep the clip for a new Start/Resume request.
    }
}

// RENAMED from enterIdleSleep: also used for the app "power off" command and a short press at power-on.
void enterDeepSleep() {
    if (digitalRead(RECORD_BUTTON_PIN) == LOW) return;
    const auto wakePin = static_cast<gpio_num_t>(RECORD_BUTTON_PIN);
    if (!check("RTC wake", esp_sleep_enable_ext0_wakeup(wakePin, 0)) ||
        !check("RTC pull-up", rtc_gpio_pullup_en(wakePin)) ||
        !check("RTC pull-down disable", rtc_gpio_pulldown_dis(wakePin))) {
        sleepAfterExpiry = false;
        lastActivity = millis();
        return;
    }
    // A press between the final pin check and sleep immediately wakes EXT0.
    Serial.println("Sleeping");
    esp_deep_sleep_start();
}

// NEW: from "off", the button must stay down for POWER_ON_HOLD_MS to power on.
// Runs before BLE starts, so a short accidental press costs almost no battery.
bool confirmPowerOnHold() {
    const uint32_t start = millis();
    uint32_t releasedSince = 0;
    while (millis() - start < POWER_ON_HOLD_MS) {
        if (digitalRead(RECORD_BUTTON_PIN) == HIGH) {
            if (!releasedSince) releasedSince = millis();
            if (millis() - releasedSince >= 30) return false;  // ignore contact bounce
        } else {
            releasedSince = 0;
        }
        delay(5);
    }
    return true;
}

// NEW: runs the power-off / restart requested by the app, after the write response went out.
void runPowerAction() {
    if (powerAction == PowerAction::NONE ||
        int32_t(millis() - powerActionAt) < 0) return;
    const PowerAction action = powerAction;
    powerAction = PowerAction::NONE;

    if (connected) check("BLE disconnect", esp_ble_gatts_close(linkInterface, linkConnection));
    delay(100);  // let the disconnect go out
    if (action == PowerAction::RESTART) {
        Serial.println("Restarting");
        esp_restart();
    }
    // OFF: wait for the button to be released, otherwise EXT0 would wake us immediately.
    while (digitalRead(RECORD_BUTTON_PIN) == LOW) delay(10);
    enterDeepSleep();
}

void checkDeadlines() {
    const uint32_t now = millis();
    if (clipId && now - clipExpiryAnchor >= CLIP_EXPIRY_MS) {
        dropClip("Clip expired");
        sleepAfterExpiry = !connected;  // CHANGED: never auto-sleep while a phone is connected
    }
    // CHANGED: no automatic sleep while connected; power-off comes from the app.
    if (ENABLE_IDLE_SLEEP && !connected && !buttonHeld && !recording && !clipId &&
        (sleepAfterExpiry || now - lastActivity >= IDLE_SLEEP_MS)) {
        enterDeepSleep();
    }
}
}  // namespace

void setup() {
    Serial.begin(115200);
    const bool buttonWake = esp_sleep_get_wakeup_cause() == ESP_SLEEP_WAKEUP_EXT0;
    if (buttonWake) rtc_gpio_deinit(static_cast<gpio_num_t>(RECORD_BUTTON_PIN));
    pinMode(RECORD_BUTTON_PIN, INPUT_PULLUP);

    if (buttonWake) {
        // NEW: power-on gate. A short press goes straight back to sleep.
        if (!confirmPowerOnHold()) enterDeepSleep();
        Serial.println("Power on");
        // The press that powered us on is not a recording: ignore it until released.
        buttonHeld = true;
        suppressPress = true;
    }

    pcm = static_cast<uint8_t *>(ps_malloc(CLIP_CAPACITY));
    if (!pcm) Serial.println("Clip PSRAM allocation failed");

    lastActivity = millis();
    updateButton();  // A button already held after a restart counts as a new press.
    setupBle();
}

void loop() {
    updateButton();
    captureAudio();
    processGattEvents();
    runPowerAction();  // NEW
    checkDeadlines();
    sendNextIndication();
    delay(1);
}
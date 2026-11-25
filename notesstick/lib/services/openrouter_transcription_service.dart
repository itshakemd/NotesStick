import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Sends a WAV recording to OpenRouter's speech-to-text endpoint and returns
/// the transcribed text.
///
/// `POST https://openrouter.ai/api/v1/audio/transcriptions` accepts an
/// OpenAI-style multipart upload (`file` + `model`) and answers with
/// `{"text": "..."}`.
class OpenRouterTranscriptionService {
  OpenRouterTranscriptionService({http.Client? client})
    : _client = client ?? http.Client();

  static final _endpoint = Uri.parse(
    'https://openrouter.ai/api/v1/audio/transcriptions',
  );
  static const _defaultModel = 'fish-audio/transcribe-2-pro:free';

  final http.Client _client;

  /// Transcribes the WAV at [audioPath] using [model] (e.g.
  /// `openai/whisper-1`) authenticated with [apiKey].
  Future<String> transcribe({
    required String audioPath,
    required String apiKey,
    required String model,
  }) async {
    final key = apiKey.trim();
    if (key.isEmpty) {
      throw StateError('Add your OpenRouter API key in Settings first.');
    }

    final request = http.MultipartRequest('POST', _endpoint)
      ..headers['Authorization'] = 'Bearer $key'
      ..fields['model'] = model.trim().isEmpty ? _defaultModel : model.trim()
      ..files.add(await http.MultipartFile.fromPath('file', audioPath));

    final http.StreamedResponse response;
    try {
      response = await _client.send(request);
    } on SocketException {
      throw const HttpException(
        'Could not reach OpenRouter. Check your connection.',
      );
    } on http.ClientException catch (error) {
      throw HttpException('Could not reach OpenRouter: ${error.message}');
    }

    final body = await response.stream.bytesToString();
    if (response.statusCode != 200) {
      throw HttpException(
        'Transcription failed: ${_serverMessage(body, response.statusCode)}',
      );
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw const FormatException('OpenRouter sent an unexpected response.');
    }
    if (decoded is Map<String, dynamic> && decoded['text'] is String) {
      return (decoded['text'] as String).trim();
    }
    throw FormatException(
      'Transcription failed: ${_serverMessage(body, response.statusCode)}',
    );
  }

  /// Releases the underlying HTTP client.
  void close() => _client.close();

  /// Extracts a human-readable message from an OpenRouter error body.
  static String _serverMessage(String body, int statusCode) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final error = decoded['error'];
        if (error is Map<String, dynamic> && error['message'] is String) {
          return error['message'] as String;
        }
        if (error is String) return error;
        if (decoded['message'] is String) return decoded['message'] as String;
      }
    } on FormatException {
      // Fall through to the raw body below.
    }
    final trimmed = body.trim();
    if (trimmed.isEmpty) return 'HTTP $statusCode';
    return trimmed.length > 200 ? trimmed.substring(0, 200) : trimmed;
  }
}

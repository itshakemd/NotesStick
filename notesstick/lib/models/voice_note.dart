/// One synced voice note: a WAV recording plus its transcription.
class VoiceNote {
  const VoiceNote({
    required this.id,
    required this.audioPath,
    required this.transcript,
    required this.createdAt,
    required this.duration,
  });

  /// Stable id (creation time in microseconds since epoch).
  final String id;

  /// Absolute path of the WAV file inside the app's documents directory.
  final String audioPath;

  /// Transcribed text; empty until transcription succeeds.
  final String transcript;

  final DateTime createdAt;
  final Duration duration;

  VoiceNote copyWith({String? transcript}) => VoiceNote(
        id: id,
        audioPath: audioPath,
        transcript: transcript ?? this.transcript,
        createdAt: createdAt,
        duration: duration,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'audioPath': audioPath,
        'transcript': transcript,
        'createdAt': createdAt.toIso8601String(),
        'durationMs': duration.inMilliseconds,
      };

  factory VoiceNote.fromJson(Map<String, dynamic> json) => VoiceNote(
        id: json['id'] as String,
        audioPath: json['audioPath'] as String,
        transcript: (json['transcript'] as String?) ?? '',
        createdAt: DateTime.parse(json['createdAt'] as String),
        duration:
            Duration(milliseconds: (json['durationMs'] as num?)?.toInt() ?? 0),
      );
}

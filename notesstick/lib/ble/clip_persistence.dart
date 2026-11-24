/// Persists a downloaded clip before telling the device it can discard it.
Future<T> persistClipBeforeAcknowledging<T>({
  required Future<T> Function() persist,
  required Future<void> Function() acknowledge,
}) async {
  final savedClip = await persist();
  await acknowledge();
  return savedClip;
}

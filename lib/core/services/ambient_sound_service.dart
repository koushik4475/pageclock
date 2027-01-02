import 'package:audioplayers/audioplayers.dart';

/// Plays bundled looping ambient soundscapes during fullscreen focus sessions.
///
/// All platform calls are guarded so widget tests and unsupported platforms
/// degrade safely to a no-op without throwing.
class AmbientSoundService {
  static const List<String> tracks = <String>['rain', 'forest', 'ocean'];

  static const Map<String, String> _trackAssets = <String, String>{
    'rain': 'audio/rain.wav',
    'forest': 'audio/forest.wav',
    'ocean': 'audio/ocean.wav',
  };

  AudioPlayer? _player;
  String? _currentTrack;
  double _volume = 0.5;
  int _opGen = 0;
  bool _disposed = false;

  String? get currentTrack => _currentTrack;
  double get volume => _volume;

  Future<void> start(String track) async {
    if (_disposed) return;
    final asset = _trackAssets[track];
    if (asset == null) {
      await stop();
      return;
    }

    final gen = ++_opGen;
    try {
      final player = _player ??= AudioPlayer();
      await player.stop();
      if (_disposed || gen != _opGen) return;
      await player.setReleaseMode(ReleaseMode.loop);
      if (_disposed || gen != _opGen) return;
      await player.setVolume(_volume.clamp(0.0, 1.0));
      if (_disposed || gen != _opGen) return;
      await player.play(AssetSource(asset));
      if (_disposed || gen != _opGen) {
        try {
          await player.stop();
        } catch (_) {}
        return;
      }
      _currentTrack = track;
    } catch (_) {
      if (gen == _opGen) {
        _currentTrack = null;
      }
      // Safe no-op in widget tests or platforms without audio plugin support.
    }
  }

  Future<void> stop() async {
    final gen = ++_opGen;
    _currentTrack = null;
    try {
      if (_disposed || gen != _opGen) return;
      await _player?.stop();
    } catch (_) {
      // Safe no-op.
    }
  }

  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    if (_disposed) return;
    try {
      await _player?.setVolume(_volume);
    } catch (_) {
      // Safe no-op.
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _opGen++;
    _currentTrack = null;
    final player = _player;
    _player = null;
    if (player == null) return;
    try {
      await player.stop();
    } catch (_) {
      // Safe no-op.
    }
    try {
      await player.dispose();
    } catch (_) {
      // Safe no-op.
    }
  }
}

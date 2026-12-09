import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import '../models/media.dart';
import '../services/api_service.dart';
import '../services/e2ee_service.dart';
import '../services/security_service.dart';
import '../theme/theme_controller.dart';
import '../utils/session.dart';

class VideoPlayerDialog extends StatefulWidget {
  final String videoUrl;
  final String token;
  final String? title;
  final MediaItem? media;

  const VideoPlayerDialog({
    super.key,
    required this.videoUrl,
    required this.token,
    this.title,
    this.media,
  });

  @override
  State<VideoPlayerDialog> createState() => _VideoPlayerDialogState();
}

class _VideoPlayerDialogState extends State<VideoPlayerDialog> {
  VideoPlayerController? _controller;
  bool _isInitialized = false;
  bool _hasError = false;
  String _errorMessage = "";
  File? _localVideoFile;

  @override
  void initState() {
    super.initState();
    if (widget.media?.isViewOnce == true) {
      SecurityService.enableSecureScreen();
    }
    _initVideoPlayer();
  }

  Future<void> _initVideoPlayer() async {
    try {
      final effectiveToken = widget.token.isNotEmpty ? widget.token : (await Session.getToken() ?? '');
      final rawBytes = await ApiService.fetchAuthenticatedBytes(widget.videoUrl, effectiveToken);
      if (rawBytes == null) {
        if (mounted) {
          setState(() {
            _hasError = true;
            _errorMessage = "Failed to download video with authentication";
          });
        }
        return;
      }

      Uint8List videoBytesToPlay = rawBytes;
      final media = widget.media;
      if (media != null && media.isEncrypted) {
        if (media.encryptedMediaKey == null || media.encryptionNonce == null) {
          throw const FormatException('Video encryption details are missing.');
        }
        final myId = await Session.getUserId();
        final cachedPartnerId = await Session.getCachedPartnerId();
        final partnerId = (myId != null && media.senderId == myId)
            ? media.receiverId
            : ((cachedPartnerId != null && media.receiverId == cachedPartnerId)
                ? cachedPartnerId
                : media.senderId);
        final partnerPubKey = await E2EEService.getPartnerPublicKey(partnerId, token: effectiveToken);

        if (partnerPubKey == null || partnerPubKey.isEmpty) {
          throw const FormatException('Partner security key is unavailable.');
        }
        final decrypted = await E2EEService.decryptMediaBytes(
          encryptedFileBytes: rawBytes,
          encryptedMediaKeyBundleJson: media.encryptedMediaKey!,
          nonceBase64: media.encryptionNonce!,
          remotePublicKeyBase64: partnerPubKey,
        );
        if (decrypted == null) throw const FormatException('Could not decrypt video.');
        videoBytesToPlay = decrypted;
      }

      if (!mounted) return;
      final tempDir = await Directory.systemTemp.createTemp('twoofus_playback_');
      final file = File('${tempDir.path}/video.mp4');
      try {
        await file.writeAsBytes(videoBytesToPlay);
        if (!mounted) return;
        _localVideoFile = file;
      } finally {
        if (_localVideoFile != file) {
          await tempDir.delete(recursive: true);
        }
      }
      final controller = VideoPlayerController.file(file);
      _controller = controller;
      await controller.initialize();
      if (!mounted) return;
      setState(() => _isInitialized = true);
      await controller.play();
    } catch (e) {
      if (mounted) {
        setState(() {
          _hasError = true;
          _errorMessage = e.toString();
        });
      }
    }
  }

  @override
  void dispose() {
    if (widget.media?.isViewOnce == true) {
      SecurityService.disableSecureScreen();
    }
    unawaited(_disposePlayback());
    super.dispose();
  }

  Future<void> _disposePlayback() async {
    try {
      await _controller?.dispose();
    } finally {
      try {
        await _localVideoFile?.parent.delete(recursive: true);
      } on FileSystemException {
        // The operating system may already have removed temporary files.
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        iconTheme: const IconThemeData(color: Colors.white),
        title: Row(
          children: [
            Expanded(
              child: Text(
                widget.title ?? "Video Player",
                style: const TextStyle(color: Colors.white, fontSize: 16),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (widget.media != null && widget.media!.isEncrypted)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.pinkAccent.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.pinkAccent.withValues(alpha: 0.4)),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.lock_rounded, color: Colors.pinkAccent, size: 12),
                    SizedBox(width: 4),
                    Text(
                      "E2EE",
                      style: TextStyle(color: Colors.pinkAccent, fontSize: 10, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      body: Center(
        child: _hasError
            ? Padding(
                padding: const EdgeInsets.all(24.0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline_rounded, color: Colors.redAccent, size: 48),
                    const SizedBox(height: 12),
                    const Text(
                      "Failed to play video",
                      style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _errorMessage,
                      style: const TextStyle(color: Colors.grey, fontSize: 12),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              )
            : !_isInitialized
                ? const Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(color: Colors.pinkAccent),
                      SizedBox(height: 16),
                      Text("Downloading & decrypting video...", style: TextStyle(color: Colors.grey)),
                    ],
                  )
                : AspectRatio(
                    aspectRatio: _controller!.value.aspectRatio,
                    child: Stack(
                      alignment: Alignment.bottomCenter,
                      children: [
                        VideoPlayer(_controller!),
                        _ControlsOverlay(controller: _controller!),
                        VideoProgressIndicator(
                          _controller!,
                          allowScrubbing: true,
                          colors: VideoProgressColors(
                            playedColor: ThemeController.currentTheme.value.accentFill,
                            bufferedColor: Colors.white24,
                            backgroundColor: Colors.white12,
                          ),
                        ),
                      ],
                    ),
                  ),
      ),
    );
  }
}

class _ControlsOverlay extends StatefulWidget {
  final VideoPlayerController controller;

  const _ControlsOverlay({required this.controller});

  @override
  State<_ControlsOverlay> createState() => _ControlsOverlayState();
}

class _ControlsOverlayState extends State<_ControlsOverlay> {
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() {
          widget.controller.value.isPlaying
              ? widget.controller.pause()
              : widget.controller.play();
        });
      },
      child: Stack(
        children: [
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            reverseDuration: const Duration(milliseconds: 200),
            child: widget.controller.value.isPlaying
                ? const SizedBox.shrink()
                : Container(
                    color: Colors.black45,
                    child: const Center(
                      child: Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 72.0,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

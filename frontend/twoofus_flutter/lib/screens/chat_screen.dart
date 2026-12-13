import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'dart:ui';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../widgets/design_system/design_system.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/message.dart';
import '../services/api_service.dart';
import '../services/e2ee_service.dart';
import '../theme/app_theme.dart';
import '../theme/theme_controller.dart';
import '../utils/session.dart';
import '../widgets/passcode_lock_button.dart';
import '../widgets/server_config_dialog.dart';
import 'change_password_screen.dart';
import 'login_screen.dart';
import 'profile_screen.dart';
import 'partner_profile_screen.dart';
import 'security_screen.dart';
import 'home_screen.dart';
import 'theme_selection_screen.dart';
import 'package:file_picker/file_picker.dart';
import 'package:record/record.dart';
import '../models/diary_memory.dart';
import '../widgets/chat_media_bubble.dart';
import '../widgets/media_composer_modal.dart';
import '../widgets/timeline_drawer.dart';
import '../widgets/encryption_verification_modal.dart';
import '../services/call_service.dart';
import '../services/local_database_service.dart';
import '../utils/date_time_utils.dart';
import 'media_gallery_screen.dart';
import '../utils/app_feedback.dart';

// ─────────────────────────────────────────────────────────────────────────────
// TwoOfUs — ChatScreen
// ─────────────────────────────────────────────────────────────────────────────
class ChatScreen extends StatefulWidget {
  final int partnerId;
  final String partnerName;

  const ChatScreen({
    super.key,
    required this.partnerId,
    required this.partnerName,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _PendingChatMessage {
  _PendingChatMessage(this.message);

  final Message message;
  E2EETextPayload? payload;
  String? publicKey;
  bool failed = false;
}

class _ChatScreenState extends State<ChatScreen> with TickerProviderStateMixin, WidgetsBindingObserver {
  static const _encryptedMessagePlaceholder = '🔒 Encrypted with previous security key';

  // ── Controllers ──────────────────────────────────────────────────────────
  final _msgCtrl     = TextEditingController();
  final _scrollCtrl = ScrollController(keepScrollOffset: false);
  final _awayFromLatest = ValueNotifier(false);
  final _memoryCtrl  = TextEditingController();
  Message? _historyAnchor;
  int _unseenMessages = 0;
  bool _metricsUpdateScheduled = false;

  // ── Search State ──────────────────────────────────────────────────────────
  final _searchCtrl       = TextEditingController();
  final _searchFocusNode  = FocusNode();
  bool _isSearching       = false;
  String _searchQuery     = '';
  List<int> _matchingMessageIds = [];
  int _currentMatchIndex  = 0;

  // ── Attachment State ──────────────────────────────────────────────────────
  XFile? _selectedImage;
  String? _selectedFileName;

  // ── Data ─────────────────────────────────────────────────────────────────
  List<Message> _messages = [];
  int?   _myId;
  String _myUsername = '';
  String? _myAvatarUrl;
  String? _partnerAvatarUrl;
  String _userToken = '';
  String? _partnerPubKey;
  bool   _loading    = true;
  bool   _isSending  = false;

  // ── Theme & Preferences ───────────────────────────────────────────────────
  bool _isDark               = true;
  bool _isOnline             = false;
  bool _isPartnerTyping      = false;
  bool _notificationsEnabled = true;
  bool _isPartnerVerified    = false;
  Timer? _presenceTimer;
  Timer? _messagePollingTimer;
  Future<void>? _messageSync;
  final _outbox = <int, _PendingChatMessage>{};
  Future<void>? _keyInitialization;
  Map<int, String> _syncedCiphertexts = {};
  List<Message> _syncedMessages = [];
  List<Message> _callLogMessages = [];
  String? _messageSnapshot;
  String? _callSnapshot;
  bool _chatOffline = false;
  int _offlinePollTicks = 0;
  bool _syncingPresence = false;
  bool _restoringDraft = false;
  int _messagePollCount = 0;
  DateTime? _lastTypingSentTime;
  String _lastComposerText = '';

  // ── Panels ────────────────────────────────────────────────────────────────
  bool _leftOpen  = false;   // memories  (swipe →)
  bool _rightOpen = false;   // settings  (swipe ←)

  // ── Chat state ────────────────────────────────────────────────────────────
  Message?    _replyingTo;
  Message?    _editingMsg;
  final Set<int>    _deletedIds  = {};
  String get _hiddenEntriesKey => 'hidden_entries_${_myId}_${widget.partnerId}';
  final Map<int, String> _reactions = {};
  String? _sendErrorMessage;

  // ── Calendar & Shared Timeline State ───────────────────────────────────────
  List<DiaryMemoryItem> _sharedMemories = [];
  bool _loadingMemories = false;
  DateTime? _selDate = DateTime.now();

  // ── Voice Recording State ─────────────────────────────────────────────────
  final AudioRecorder _audioRecorder = AudioRecorder();
  bool _isRecording = false;
  int _recordDuration = 0;
  Timer? _recordTimer;
  String? _recordFilePath;
  bool _hasInputText = false;

  // ── Animation ─────────────────────────────────────────────────────────────
  late AnimationController _pulseCtrl;
  bool get _reduceMotion => MediaQuery.disableAnimationsOf(context);

  // ── Palette ───────────────────────────────────────────────────────────────
  AppTheme get _theme   => ThemeController.currentTheme.value;
  Color get _rose       => _theme.primary;
  Color get _violet     => _theme.secondary;

  Color get _bg         => _theme.bg;
  Color get _surf       => _theme.surface;
  Color get _text       => _theme.textPrimary;
  Color get _sub        => _theme.textMuted;
  Color get _border     => _theme.border;


  // ── Lifecycle ─────────────────────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pulseCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));
    _scrollCtrl.addListener(_updateLatestPosition);
    _msgCtrl.addListener(_onTypingChanged);
    _initialize();
    _startPresencePolling();
    _startMessagePolling();
    CallService.startIncomingCallWatcher(context);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updatePulse();
  }

  void _updatePulse() {
    if (!_reduceMotion && _isRecording) {
      if (!_pulseCtrl.isAnimating) _pulseCtrl.repeat(reverse: true);
    } else {
      _pulseCtrl.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _presenceTimer?.cancel();
    _messagePollingTimer?.cancel();
    _recordTimer?.cancel();
    _audioRecorder.dispose();
    _msgCtrl.removeListener(_onTypingChanged);
    _msgCtrl.dispose();
    _scrollCtrl.dispose();
    _awayFromLatest.dispose();
    _memoryCtrl.dispose();
    _pulseCtrl.dispose();
    _searchCtrl.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.inactive) {
      _messagePollingTimer?.cancel();
      _presenceTimer?.cancel();
      _pulseCtrl.stop();
      ApiService.sendOfflineStatus(token: _userToken);
      if (_lastTypingSentTime != null) {
        _lastTypingSentTime = null;
        ApiService.sendTypingStatus(partnerId: widget.partnerId, isTyping: false, token: _userToken);
      }
    } else if (state == AppLifecycleState.resumed) {
      _startPresencePolling();
      _startMessagePolling();
      _updatePulse();
      if (!_loading) unawaited(_syncMessagesLive(refreshCalls: true));
    }
  }

  void _onTypingChanged() {
    final draft = _msgCtrl.text;
    if (_lastComposerText == draft) return;
    _lastComposerText = draft;
    if (_restoringDraft) return;
    final myId = _myId;
    if (_editingMsg == null && myId != null) {
      Session.setChatDraft(myId, widget.partnerId, draft);
    }
    final hasText = draft.trim().isNotEmpty;
    if (hasText != _hasInputText) {
      setState(() => _hasInputText = hasText);
    }
    if (hasText) {
      final now = DateTime.now();
      if (_lastTypingSentTime == null || now.difference(_lastTypingSentTime!).inSeconds >= 2) {
        _lastTypingSentTime = now;
        ApiService.sendTypingStatus(partnerId: widget.partnerId, isTyping: true, token: _userToken);
      }
    } else {
      if (_lastTypingSentTime != null) {
        _lastTypingSentTime = null;
        ApiService.sendTypingStatus(partnerId: widget.partnerId, isTyping: false, token: _userToken);
      }
    }
  }

  // ── Real-Time Message Polling ─────────────────────────────────────────────
  void _startMessagePolling() {
    _messagePollingTimer?.cancel();
    _messagePollingTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted || _loading || _messageSync != null) return;
      if (_chatOffline && ++_offlinePollTicks % 5 != 0) return;
      unawaited(_syncMessagesLive());
    });
  }

  // ── Presence & Polling ────────────────────────────────────────────────────
  int _presenceCheckCount = 0;
  bool _isDisconnecting = false;

  void _startPresencePolling() {
    _presenceTimer?.cancel();
    _syncPresence();
    _presenceTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      _syncPresence();
    });
  }

  Future<void> _handlePartnerDisconnected() async {
    if (_isDisconnecting || !mounted) return;
    _isDisconnecting = true;

    _presenceTimer?.cancel();
    _messagePollingTimer?.cancel();

    await Session.clearPartner();

    if (!mounted) return;
    AppFeedback.showInfo(context, "Partner disconnected. Returned to connection menu.");

    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const HomeScreen()),
      (route) => false,
    );
  }

  Future<void> _syncPresence() async {
    if (_syncingPresence || _userToken.isEmpty) return;
    _syncingPresence = true;
    try {
      ApiService.sendHeartbeat(token: _userToken);

      // Periodically check if partner has unpaired/disconnected
      _presenceCheckCount++;
      if (_presenceCheckCount % 3 == 0 && _myId != null) {
        final pairStatus = await ApiService.getPairStatus(_myId!, token: _userToken);
        if (pairStatus != null && pairStatus['connected'] == false && mounted) {
          await _handlePartnerDisconnected();
          return;
        }
      }

      final status = await ApiService.getOnlineStatus(widget.partnerId, token: _userToken);
      if (status != null && mounted) {
        final online = status['is_online'] == true;
        final typing = status['is_typing'] == true;
        if (_isOnline != online || _isPartnerTyping != typing) {
          setState(() {
            _isOnline = online;
            _isPartnerTyping = typing;
          });
        }
      }
    } catch (_) {
      // Presence is refreshed on the next poll.
    } finally {
      _syncingPresence = false;
    }
  }

  // ── Init ──────────────────────────────────────────────────────────────────
  Future<void> _initialize() async {
    _myId = await Session.getUserId();
    final prefs = await SharedPreferences.getInstance();
    final token = await Session.getToken();
    if (!mounted) return;
    if (_myId case final myId?) {
      final hidden = prefs.getStringList(_hiddenEntriesKey) ?? const <String>[];
      _deletedIds.addAll(hidden.map(int.tryParse).whereType<int>());
      _restoringDraft = true;
      if (_msgCtrl.text.isEmpty) {
        _msgCtrl.text = Session.getChatDraft(myId, widget.partnerId);
      }
      _restoringDraft = false;
      _hasInputText = _msgCtrl.text.trim().isNotEmpty;
      _keyInitialization = E2EEService.initialize(userId: myId);
    }
    if (mounted) {
      setState(() {
        _myUsername = prefs.getString('username') ?? 'You';
        _userToken = token ?? '';
      });
    }
    _loadMyProfile();
    _loadPartnerProfile();
    try {
      if (_myId != null) {
        await _loadMessages();
        unawaited(_syncPresence());
      }
    } catch (e) {
      if (kDebugMode) print("LOAD MESSAGES ERROR: $e");
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _loadMyProfile() async {
    final userId = await Session.getUserId();
    if (userId != null) {
      try {
        final prof = await ApiService.getProfile(userId);
        if (prof != null && mounted) {
          setState(() {
            if (prof['username'] != null && prof['username'].toString().isNotEmpty) {
              _myUsername = prof['username'].toString();
            }
            _myAvatarUrl = prof['avatar_url']?.toString();
          });
        }
      } catch (_) {}
    }
  }

  Future<void> _loadPartnerProfile() async {
    try {
      final prof = await ApiService.getProfile(widget.partnerId);
      if (prof != null && mounted) {
        setState(() {
          _partnerAvatarUrl = prof['avatar_url']?.toString();
          if (prof.containsKey('is_online')) {
            _isOnline = prof['is_online'] == true;
          }
        });
      }
    } catch (_) {}
  }

  List<Message> _synthesizeCallLogMessages(List<dynamic> history) {
    List<Message> logs = [];
    for (var item in history) {
      if (item is! Map<String, dynamic>) continue;
      final callId = item['id'] as int? ?? 0;
      final callerId = item['caller_id'] as int? ?? 0;
      final receiverId = item['receiver_id'] as int? ?? 0;
      final callType = item['call_type'] as String? ?? 'voice';
      final status = item['status'] as String? ?? 'ended';
      final duration = item['duration_seconds'] as int? ?? 0;
      final endedAt = item['ended_at'] as String?;
      final createdAtStr = item['created_at'] as String?;

      DateTime dt = DateTime.now();
      if (createdAtStr != null) {
        dt = DateTime.tryParse(createdAtStr) ?? dt;
      }

      final payload = {
        'call_id': callId,
        'caller_id': callerId,
        'receiver_id': receiverId,
        'call_type': callType,
        'status': status,
        'duration_seconds': duration,
        'ended_at': endedAt,
      };

      logs.add(Message(
        id: -callId,
        senderId: callerId,
        receiverId: receiverId,
        content: 'CALL_LOG:${jsonEncode(payload)}',
        nonce: null,
        isEncrypted: false,
        isEdited: false,
        createdAt: dt,
        mediaAttachments: const [],
      ));
    }
    return logs;
  }

  Future<void> _loadMessages() async {
    final myId = _myId;
    if (myId == null || !mounted) return;
    if (_loading) {
      final cache = LocalDatabaseService.instance;
      final localMessages = await cache.getCachedMessages(
        myId: myId,
        partnerId: widget.partnerId,
      );
      final localCalls = await cache.getCachedCallLogs(
        myId: myId,
        partnerId: widget.partnerId,
      );
      if (!mounted) return;
      _syncedMessages = localMessages;
      _callLogMessages = _synthesizeCallLogMessages(localCalls);
      final cached = [...localMessages, ..._callLogMessages]
        ..removeWhere((message) => _deletedIds.contains(message.id))
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      if (cached.isNotEmpty) {
        setState(() {
          _messages = cached;
          _historyAnchor ??= cached.last;
          _loading = false;
        });
      }
    }
    await _syncMessagesLive(refreshCalls: true);
  }

  Future<void> _syncMessagesLive({bool refreshCalls = false}) async {
    final myId = _myId;
    if (myId == null || !mounted) return;
    if (_messageSync case final running?) {
      await running;
      if (!refreshCalls || !mounted) return;
      // An explicit refresh may follow a send or edit during a poll.
      return _syncMessagesLive(refreshCalls: true);
    }
    final sync = _refreshMessages(myId, refreshCalls: refreshCalls);
    _messageSync = sync;
    try {
      await sync;
    } finally {
      _messageSync = null;
    }
  }

  Future<void> _refreshMessages(int myId, {required bool refreshCalls}) async {
    try {
      final refreshDetails = refreshCalls || ++_messagePollCount % 5 == 0;
      final calls = refreshDetails
          ? ApiService.getCallHistory(widget.partnerId, token: _userToken)
          : Future<List<dynamic>?>.value(null);
      final result = await ApiService.getMessages(myId, widget.partnerId, token: _userToken);
      if (!mounted) return;
      if (result == null) {
        if (!_chatOffline || _loading) {
          setState(() {
            _chatOffline = true;
            _loading = false;
          });
        }
        return;
      }

      final snapshot = jsonEncode(result);
      final callHistory = await calls;
      if (!mounted) return;
      final callSnapshot = callHistory == null ? null : jsonEncode(callHistory);
      final previousPartnerKey = _partnerPubKey;
      if (refreshDetails || previousPartnerKey == null) {
        _partnerPubKey = await E2EEService.getPartnerPublicKey(
          widget.partnerId,
          token: _userToken,
          forceRefresh: true,
        ) ?? previousPartnerKey;
      }
      final messagesChanged = snapshot != _messageSnapshot ||
          previousPartnerKey != _partnerPubKey;
      final callsChanged = callSnapshot != null && callSnapshot != _callSnapshot;
      if (!messagesChanged && !callsChanged && !_chatOffline && !_loading && _outbox.isEmpty) {
        return;
      }
      final rawMessages = (messagesChanged || _outbox.isNotEmpty)
          ? result.map((row) => Message.fromJson(row)).toList()
          : const <Message>[];
      if (callsChanged) {
        _callLogMessages = _synthesizeCallLogMessages(callHistory!);
      }

      if (messagesChanged) {
        if (rawMessages.any((message) => message.isEncrypted)) {
          await _keyInitialization;
        }
        final verified = await E2EEService.isPartnerVerified(widget.partnerId);
        final previous = {for (final message in _syncedMessages) message.id: message};
        final updated = <Message>[];
        for (final message in rawMessages) {
          if (!message.isEncrypted || message.content.isEmpty) {
            updated.add(message);
            continue;
          }
          final old = previous[message.id];
          final partnerKey = _partnerPubKey;
          final canReuse = old != null && old.nonce != null &&
              old.nonce == message.nonce &&
              _syncedCiphertexts[message.id] == message.content &&
              old.content != _encryptedMessagePlaceholder;
          final content = canReuse
              ? old.content
              : (partnerKey == null || message.nonce == null
                    ? _encryptedMessagePlaceholder
                    : await E2EEService.decryptText(
                        ciphertextBase64: message.content,
                        nonceBase64: message.nonce!,
                        remotePublicKeyBase64: partnerKey,
                      ));
          updated.add(Message(
            id: message.id,
            senderId: message.senderId,
            receiverId: message.receiverId,
            content: content,
            nonce: message.nonce,
            isEncrypted: true,
            isEdited: message.isEdited,
            createdAt: message.createdAt,
            mediaAttachments: message.mediaAttachments,
          ));
        }
        if (!mounted) return;
        _isPartnerVerified = verified && !E2EEService.hasKeyChangedRecently(widget.partnerId);
        _syncedMessages = updated;
        _syncedCiphertexts = {
          for (final message in rawMessages)
            if (message.isEncrypted) message.id: message.content,
        };
      }

      if (messagesChanged || callsChanged || _chatOffline || _loading || _outbox.isNotEmpty) {
        final combined = [..._syncedMessages, ..._callLogMessages]
          ..removeWhere((message) => _deletedIds.contains(message.id))
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        final wasAtBottom = !_scrollCtrl.hasClients ||
            (_scrollCtrl.position.extentBefore < 24 &&
                !_scrollCtrl.position.isScrollingNotifier.value);
        final previousIds = {for (final message in _messages) message.id};
        final lastMessageTime = _messages.lastOrNull?.createdAt;
        final newIncoming = _messageSnapshot == null && lastMessageTime == null
            ? 0
            : combined.where((message) =>
                message.id > 0 &&
                message.senderId != myId &&
                !previousIds.contains(message.id) &&
                (lastMessageTime == null || !message.createdAt.isBefore(lastMessageTime))).length;
        final delivered = {
          for (final message in rawMessages)
            if (message.senderId == myId && message.nonce != null) message.nonce!,
        };
        setState(() {
          _messages = combined;
          _historyAnchor ??= combined.lastOrNull;
          if (!wasAtBottom || _isSearching) _unseenMessages += newIncoming;
          _refreshSearchMatches();
          _outbox.removeWhere((_, pending) =>
              pending.payload != null && delivered.contains(pending.payload!.nonce));
          _chatOffline = false;
          _offlinePollTicks = 0;
          _loading = false;
        });
        if (wasAtBottom && !_isSearching) {
          if (newIncoming > 0) HapticFeedback.lightImpact();
          _scrollToBottom(animate: false, follow: true);
        }
      }

      if (messagesChanged) {
        _messageSnapshot = snapshot;
        final cached = _syncedMessages.where((message) =>
            !_deletedIds.contains(message.id) &&
            message.content != _encryptedMessagePlaceholder).toList();
        await LocalDatabaseService.instance.saveMessages(
          cached,
          replaceConversation: _syncedMessages.any((message) =>
                  message.content == _encryptedMessagePlaceholder)
              ? null
              : (myId, widget.partnerId),
        );
      }
      if (callsChanged && mounted) {
        _callSnapshot = callSnapshot;
        await LocalDatabaseService.instance.saveCallLogs(callHistory!.where((row) {
          return row is Map && row['id'] is int && !_deletedIds.contains(-(row['id'] as int));
        }).toList());
      }
    } catch (error) {
      if (kDebugMode) debugPrint('Could not refresh chat: $error');
      if (mounted) setState(() => _loading = false);
    }
  }

  // ── Attachment Helpers ───────────────────────────────────────────────────
  void _removeSelectedMedia() {
    setState(() {
      _selectedImage = null;
      _selectedFileName = null;
    });
  }

  Future<void> _pickPhotos() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: true,
      );
      if (result != null && result.files.isNotEmpty) {
        final files = result.files.where((f) => f.path != null).map((f) => File(f.path!)).toList();
        if (files.isNotEmpty) {
          _showMediaComposer(files);
          return;
        }
      }
    } catch (_) {
      // Fallback to ImagePicker gallery selection
      try {
        final picker = ImagePicker();
        final pickedImages = await picker.pickMultiImage();
        if (pickedImages.isNotEmpty) {
          _showMediaComposer(pickedImages.map((x) => File(x.path)).toList());
          return;
        }
        final singleImage = await picker.pickImage(source: ImageSource.gallery);
        if (singleImage != null) {
          _showMediaComposer([File(singleImage.path)]);
          return;
        }
      } catch (e) {
        _toast("Error selecting photos: $e", isError: true);
      }
    }
  }

  Future<void> _pickCamera() async {
    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(source: ImageSource.camera, imageQuality: 85);
      if (picked != null) {
        _showMediaComposer([File(picked.path)]);
      }
    } catch (e) {
      _toast("Error launching camera: $e", isError: true);
    }
  }

  Future<void> _pickVideos() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.video,
        allowMultiple: true,
      );
      if (result != null && result.files.isNotEmpty) {
        final files = result.files.where((f) => f.path != null).map((f) => File(f.path!)).toList();
        if (files.isNotEmpty) {
          _showMediaComposer(files);
          return;
        }
      }
    } catch (_) {
      // Fallback to ImagePicker video selection if native FilePicker channel needs restart
      try {
        final picker = ImagePicker();
        final pickedVideo = await picker.pickVideo(source: ImageSource.gallery);
        if (pickedVideo != null) {
          _showMediaComposer([File(pickedVideo.path)]);
          return;
        }
      } catch (e) {
        _toast("Error selecting videos: $e", isError: true);
      }
    }
  }

  Future<void> _pickDocuments() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: true,
      );
      if (result != null && result.files.isNotEmpty) {
        final files = result.files.where((f) => f.path != null).map((f) => File(f.path!)).toList();
        if (files.isNotEmpty) {
          _showMediaComposer(files);
        }
      }
    } catch (e) {
      _toast("Error selecting document: $e", isError: true);
    }
  }

  void _showMediaComposer(List<File> files) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (ctx) => MediaComposerModal(
          receiverId: widget.partnerId,
          selectedFiles: files,
          token: _userToken,
          partnerPubKey: _partnerPubKey,
          onSendComplete: (uploadedMediaIds, caption) async {
            if (_myId != null) {
              if (_partnerPubKey == null || _partnerPubKey!.isEmpty) {
                _partnerPubKey = await E2EEService.getPartnerPublicKey(widget.partnerId, token: _userToken);
              }
              if (_partnerPubKey == null || _partnerPubKey!.isEmpty) {
                setState(() {
                  _sendErrorMessage = "Cannot send media: Partner security key unavailable.";
                });
                return; // FAIL CLOSED: Send nothing!
              }

              // Encrypt caption (or encrypt empty placeholder for strict encrypted envelope)
              final payload = await E2EEService.encryptText(caption, _partnerPubKey!);
              if (payload == null) {
                setState(() {
                  _sendErrorMessage = "Cannot send media: Encryption failed.";
                });
                return; // FAIL CLOSED: Send nothing!
              }

              final ok = await ApiService.sendMessage(
                _myId!,
                widget.partnerId,
                payload.ciphertext,
                nonce: payload.nonce,
                isEncrypted: true,
                mediaIds: uploadedMediaIds,
              );
              if (ok) {
                await _loadMessages();
                _scrollToBottom();
              }
            }
          },
        ),
      ),
    );
  }

  void _showAttachmentSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        decoration: BoxDecoration(
          color: _surf,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          border: Border.all(color: _border),
        ),
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 38, height: 4,
              decoration: BoxDecoration(
                color: _sub.withOpacity(0.4),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 18),
            Text(
              "Share Media & Content",
              style: TextStyle(color: _text, fontSize: 16, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 20),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _attachOption(
                  icon: Icons.camera_alt_rounded,
                  label: "Camera",
                  color: Colors.pinkAccent,
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickCamera();
                  },
                ),
                _attachOption(
                  icon: Icons.photo_library_rounded,
                  label: "Photos",
                  color: Colors.purpleAccent,
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickPhotos();
                  },
                ),
                _attachOption(
                  icon: Icons.videocam_rounded,
                  label: "Video",
                  color: Colors.deepPurpleAccent,
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickVideos();
                  },
                ),
                _attachOption(
                  icon: Icons.insert_drive_file_rounded,
                  label: "Document",
                  color: Colors.blueAccent,
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickDocuments();
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _attachOption({
    required IconData icon,
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 54, height: 54,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withOpacity(0.15),
              border: Border.all(color: color.withOpacity(0.35)),
            ),
            child: Icon(icon, color: color, size: 24),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            style: TextStyle(color: _text, fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  Widget _buildMediaPreviewBar() {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: _bg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _rose.withOpacity(0.3)),
      ),
      child: Row(
        children: [
          if (_selectedImage != null && !kIsWeb)
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Image.file(
                File(_selectedImage!.path),
                width: 42,
                height: 42,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(Icons.image_rounded, color: _rose, size: 28),
              ),
            )
          else
            Container(
              width: 42, height: 42,
              decoration: BoxDecoration(
                color: _rose.withOpacity(0.15),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(Icons.attachment_rounded, color: _rose, size: 22),
            ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _selectedFileName ?? "Photo / Media attached",
                  style: TextStyle(color: _text, fontSize: 13, fontWeight: FontWeight.bold),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  "Ready to send with message",
                  style: TextStyle(color: _sub, fontSize: 11),
                ),
              ],
            ),
          ),
          IconButton(
            icon: Icon(Icons.close_rounded, color: _sub, size: 18),
            onPressed: _removeSelectedMedia,
          ),
        ],
      ),
    );
  }

  // ── Voice Recording & Audio Messaging ─────────────────────────────────────
  String _formatVoiceDuration(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return "$m:${s.toString().padLeft(2, '0')}";
  }

  Future<void> _startRecording() async {
    try {
      if (!await _audioRecorder.hasPermission()) {
        if (mounted) {
          AppFeedback.showError(context, 'Microphone permission is required to record voice notes.');
        }
        return;
      }

      final tempDir = Directory.systemTemp;
      final path = "${tempDir.path}/voice_${DateTime.now().millisecondsSinceEpoch}.m4a";
      _recordFilePath = path;
      _recordDuration = 0;

      await _audioRecorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 128000,
          sampleRate: 44100,
        ),
        path: path,
      );

      HapticFeedback.mediumImpact();
      _recordTimer?.cancel();
      _recordTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (mounted) {
          setState(() {
            _recordDuration++;
          });
        }
      });

      setState(() {
        _isRecording = true;
      });
      _updatePulse();
    } catch (e) {
      if (kDebugMode) print('[VoiceNote] error starting recording: $e');
      if (mounted) {
        AppFeedback.showError(context, 'Could not start audio recording: $e');
      }
    }
  }

  Future<void> _cancelRecording() async {
    _recordTimer?.cancel();
    try {
      await _audioRecorder.stop();
    } catch (_) {}

    if (_recordFilePath != null) {
      final f = File(_recordFilePath!);
      if (f.existsSync()) {
        try { f.deleteSync(); } catch (_) {}
      }
    }

    HapticFeedback.lightImpact();
    if (mounted) {
      setState(() {
        _isRecording = false;
        _recordDuration = 0;
        _recordFilePath = null;
      });
      _updatePulse();
    }
  }

  Future<void> _stopAndSendRecording() async {
    _recordTimer?.cancel();
    final durationSeconds = _recordDuration;
    String? recordedPath;
    try {
      recordedPath = await _audioRecorder.stop();
    } catch (e) {
      if (kDebugMode) print('[VoiceNote] error stopping recording: $e');
    }

    final finalPath = recordedPath ?? _recordFilePath;

    if (!mounted) return;
    setState(() {
      _isRecording = false;
      _recordDuration = 0;
      _recordFilePath = null;
    });
    _updatePulse();

    if (durationSeconds < 1 || finalPath == null) {
      if (finalPath != null) {
        final f = File(finalPath);
        if (f.existsSync()) {
          try { f.deleteSync(); } catch (_) {}
        }
      }
      return;
    }

    final audioFile = File(finalPath);
    if (!audioFile.existsSync() || audioFile.lengthSync() == 0) {
      return;
    }

    setState(() => _isSending = true);

    try {
      if (_partnerPubKey == null || _partnerPubKey!.isEmpty) {
        _partnerPubKey = await E2EEService.getPartnerPublicKey(widget.partnerId, token: _userToken);
      }
      if (_partnerPubKey == null || _partnerPubKey!.isEmpty) {
        setState(() {
          _isSending = false;
          _sendErrorMessage = 'Cannot send voice note: Partner security key unavailable.';
        });
        return;
      }

      final encPayload = await E2EEService.encryptFile(audioFile, _partnerPubKey!);
      if (encPayload == null) {
        setState(() {
          _isSending = false;
          _sendErrorMessage = 'Cannot send voice note: Encryption failed.';
        });
        return;
      }

      final tempDir = Directory.systemTemp;
      final encTempPath = "${tempDir.path}/enc_voice_${DateTime.now().millisecondsSinceEpoch}.m4a";
      final encTempFile = File(encTempPath);
      await encTempFile.writeAsBytes(encPayload.encryptedBytes);

      final results = await ApiService.uploadMediaFiles(
        widget.partnerId,
        [encTempFile],
        _userToken,
        isEncrypted: true,
        encryptedMediaKey: encPayload.encryptedMediaKey,
        encryptionNonce: encPayload.nonce,
      );

      try { if (encTempFile.existsSync()) encTempFile.deleteSync(); } catch (_) {}
      try { if (audioFile.existsSync()) audioFile.deleteSync(); } catch (_) {}

      if (results != null && results.isNotEmpty) {
        final mediaId = results.first['media_id'] as int;
        final caption = 'Voice Note (${_formatVoiceDuration(Duration(seconds: durationSeconds))})';
        final captionPayload = await E2EEService.encryptText(caption, _partnerPubKey!);

        if (captionPayload != null) {
          final ok = await ApiService.sendMessage(
            _myId!,
            widget.partnerId,
            captionPayload.ciphertext,
            nonce: captionPayload.nonce,
            isEncrypted: true,
            mediaIds: [mediaId],
          );
          if (ok) {
            await _syncMessagesLive();
            _scrollToBottom();
          } else {
            setState(() {
              _sendErrorMessage = 'Failed to deliver voice note.';
            });
          }
        }
      } else {
        setState(() {
          _sendErrorMessage = 'Failed to upload voice note.';
        });
      }
    } catch (e) {
      if (kDebugMode) print('[VoiceNote] send error: $e');
      setState(() {
        _sendErrorMessage = 'Voice note error: $e';
      });
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  // ── Messaging ─────────────────────────────────────────────────────────────
  Future<void> _sendMessage() async {
    final myId = _myId;
    if (myId == null || _isSending) return;
    final draft = _msgCtrl.text;
    var text = draft.trim();
    if (_selectedImage != null) {
      final label = _selectedFileName ?? 'photo.jpg';
      text = text.isEmpty ? '📷 [Photo] $label' : '📷 [Photo] $label\n$text';
    } else if (_selectedFileName != null) {
      final label = '📁 [File] $_selectedFileName';
      text = text.isEmpty ? label : '$label\n$text';
    }
    if (text.isEmpty) return;
    final editing = _editingMsg;
    if (editing != null) {
      await _sendEdit(editing, text, draft);
      return;
    }

    final reply = _replyingTo;
    if (reply != null) {
      final excerpt = reply.content.replaceAll(RegExp(r'\s+'), ' ').trim();
      final quote = excerpt.characters.take(100).toString();
      text = '> $quote${quote == excerpt ? '' : '…'}\n$text';
    }
    final pending = _PendingChatMessage(Message(
      id: -DateTime.now().microsecondsSinceEpoch,
      senderId: myId,
      receiverId: widget.partnerId,
      content: text,
      isEncrypted: true,
      createdAt: DateTime.now(),
    ));
    _msgCtrl.clear();
    _removeSelectedMedia();
    HapticFeedback.lightImpact();
    setState(() {
      _outbox[pending.message.id] = pending;
      _historyAnchor ??= pending.message;
      _replyingTo = null;
      _sendErrorMessage = null;
    });
    _scrollToBottom();
    await _deliverMessage(pending);
  }

  Future<void> _sendEdit(Message message, String text, String draft) async {
    setState(() {
      _isSending = true;
      _sendErrorMessage = null;
    });
    try {
      final payload = await _encryptForPartner(text);
      if (!mounted) return;
      final success = payload != null && await ApiService.editMessage(
        message.id,
        payload.ciphertext,
        nonce: payload.nonce,
        isEncrypted: true,
        token: _userToken,
      );
      if (!mounted) return;
      if (success) {
        _toast("Message updated");
        final restoreDraft = _msgCtrl.text == draft;
        _removeSelectedMedia();
        setState(() {
          _editingMsg = null;
          _replyingTo = null;
        });
        if (restoreDraft) _restoreComposerDraft();
        await _loadMessages();
      } else {
        setState(() => _sendErrorMessage = 'Could not update the message. Try again.');
      }
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  Future<E2EETextPayload?> _encryptForPartner(String text) async {
    await _keyInitialization;
    _partnerPubKey ??= await E2EEService.getPartnerPublicKey(widget.partnerId, token: _userToken);
    final key = _partnerPubKey;
    if (key == null || key.isEmpty) return null;
    return E2EEService.encryptText(text, key);
  }

  void _restoreComposerDraft() {
    final myId = _myId;
    _msgCtrl.text = myId == null ? '' : Session.getChatDraft(myId, widget.partnerId);
  }

  Future<void> _deliverMessage(_PendingChatMessage pending) async {
    if (_isSending) return;
    setState(() {
      _isSending = true;
      pending.failed = false;
    });
    try {
      final message = pending.message;
      if (pending.payload != null) {
        // Check for a send that reached the server before the connection dropped.
        await _syncMessagesLive(refreshCalls: true);
        if (!mounted || !_outbox.containsKey(message.id) || _chatOffline) return;
        if (pending.publicKey != _partnerPubKey) pending.payload = null;
      }
      final payload = pending.payload ??= await _encryptForPartner(message.content);
      pending.publicKey = _partnerPubKey;
      if (!mounted || payload == null) return;

      final id = await ApiService.sendMessageWithId(
        message.senderId,
        message.receiverId,
        payload.ciphertext,
        nonce: payload.nonce,
        isEncrypted: true,
        token: _userToken,
      );
      if (!mounted || id == null) return;
      setState(() {
        _outbox.remove(message.id);
        if (!_messages.any((item) => item.id == id)) {
          _messages.add(Message(
            id: id,
            senderId: message.senderId,
            receiverId: message.receiverId,
            content: message.content,
            nonce: payload.nonce,
            isEncrypted: true,
            createdAt: message.createdAt,
          ));
        }
      });
      await _syncMessagesLive(refreshCalls: true);
    } finally {
      if (mounted) {
        setState(() {
          _isSending = false;
          pending.failed = _outbox.containsKey(pending.message.id);
        });
      }
    }
  }

  void _updateLatestPosition() {
    if (!_scrollCtrl.hasClients || !_scrollCtrl.position.hasContentDimensions) return;
    final away = _scrollCtrl.position.extentBefore > 56;
    if (_awayFromLatest.value != away) {
      _awayFromLatest.value = away;
      if (!away && !_isSearching && _unseenMessages != 0) {
        setState(() => _unseenMessages = 0);
      }
    }
  }

  void _scheduleLatestPositionUpdate() {
    if (_metricsUpdateScheduled) return;
    _metricsUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _metricsUpdateScheduled = false;
      if (mounted) _updateLatestPosition();
    });
  }

  void _scrollToBottom({bool animate = true, bool follow = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients || _isSearching) return;
      final position = _scrollCtrl.position;
      if (position.extentBefore < 1) return;
      if (follow && position.isScrollingNotifier.value) return;
      if (position.extentBefore > position.viewportDimension * 2) {
        final newest = _visibleMessages.lastOrNull;
        if (newest != null) _setHistoryAnchor(newest);
        return;
      }
      if (!animate || _reduceMotion) {
        position.jumpTo(position.minScrollExtent);
      } else {
        unawaited(position.animateTo(
          position.minScrollExtent,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        ));
      }
    });
  }

  void _jumpToLatest() {
    final newest = _visibleMessages.lastOrNull;
    if (newest == null) return;
    setState(() => _unseenMessages = 0);
    _scrollToBottom();
  }

  void _setHistoryAnchor(Message message) {
    if (_historyAnchor?.id != message.id) {
      setState(() => _historyAnchor = message);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollCtrl.hasClients) _scrollCtrl.jumpTo(0);
    });
  }

  void _openLeft() {
    setState(() {
      _leftOpen = true;
      _rightOpen = false;
    });
    _loadMemories();
  }
  void _openRight()   => setState(() { _rightOpen = true; _leftOpen = false;  });
  void _closeAll()    => setState(() { _leftOpen = false; _rightOpen = false; });

  void _openGallery() {
    _closeAll();
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MediaGalleryScreen(
          partnerId: widget.partnerId,
          partnerName: widget.partnerName,
          token: _userToken,
        ),
      ),
    );
  }

  // ── Message options ───────────────────────────────────────────────────────
  Future<void> _deleteEntry(Message msg, {required bool forEveryone}) async {
    final isCall = msg.id < 0;
    try {
      if (forEveryone) {
        final deleted = isCall
            ? await ApiService.deleteCallSession(-msg.id, token: _userToken)
            : await ApiService.deleteMessage(msg.id, token: _userToken);
        if (!deleted) {
          _toast('Could not delete for everyone. Try again.', isError: true);
          return;
        }
      } else {
        final prefs = await SharedPreferences.getInstance();
        final hidden = prefs.getStringList(_hiddenEntriesKey) ?? <String>[];
        final saved = await prefs.setStringList(
          _hiddenEntriesKey,
          {...hidden, msg.id.toString()}.toList(),
        );
        if (!saved) {
          _toast('Could not delete on this device. Try again.', isError: true);
          return;
        }
      }
      if (mounted) {
        setState(() {
          _deletedIds.add(msg.id);
          _messages.removeWhere((item) => item.id == msg.id);
          _refreshSearchMatches();
          if (_replyingTo?.id == msg.id) _replyingTo = null;
          if (_editingMsg?.id == msg.id) {
            _editingMsg = null;
            _restoreComposerDraft();
          }
        });
      }
      final cache = LocalDatabaseService.instance;
      if (isCall) {
        await cache.deleteCallLog(-msg.id);
      } else {
        await cache.deleteMessage(msg.id);
      }
      _toast(forEveryone ? 'Deleted for everyone' : 'Deleted on this device');
    } catch (_) {
      _toast('Could not delete. Try again.', isError: true);
    }
  }

  void _showMsgOptions(Message msg) {
    final isMe = msg.senderId == _myId;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _optionsSheet(ctx, msg, isMe),
    );
  }

  // ── Helpers ───────────────────────────────────────────────────────────────
  bool _sameDay(DateTime a, DateTime b) => DateTimeUtils.isSameDay(a, b);

  String _fmtTime(DateTime dt) => DateTimeUtils.formatTime(dt);

  String _fmtDateLabel(DateTime dt) => DateTimeUtils.formatDateLabel(dt);

  void _toast(String msg, {bool isError = false}) {
    if (!mounted) return;
    if (isError) {
      AppFeedback.showError(context, msg);
    } else {
      AppFeedback.showSuccess(context, msg);
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // BUILD
  // ═══════════════════════════════════════════════════════════════════════════
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AppTheme>(
      valueListenable: ThemeController.currentTheme,
      builder: (context, activeTheme, _) {
        final sw  = MediaQuery.of(context).size.width;
        final pw  = sw * 0.86;

        return Scaffold(
          backgroundColor: _bg,
      body: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragEnd: (d) {
          if (_leftOpen || _rightOpen) { _closeAll(); return; }
          final v = d.primaryVelocity ?? 0;
          if (v > 250) _openLeft();
          else if (v < -250) _openRight();
        },
        child: Stack(
          children: [
            // ── Main content ──────────────────────────────────────────────
            SafeArea(
              child: Column(
                children: [
                  _buildAppBar(),
                  _buildKeyChangedBanner(activeTheme),
                  if (_chatOffline) _buildConnectionBanner(),
                  Expanded(child: _buildChatHistory()),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    child: (_replyingTo != null || _editingMsg != null)
                        ? _buildContextBar()
                        : const SizedBox.shrink(),
                  ),
                  _buildInputBar(),
                ],
              ),
            ),

            // ── Scrim ─────────────────────────────────────────────────────
            if (_leftOpen || _rightOpen)
              GestureDetector(
                onTap: _closeAll,
                child: Container(color: Colors.black.withOpacity(0.52)),
              ),

            // ── Left panel — Memories (swipe right) ───────────────────────
            AnimatedPositioned(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOutCubic,
              left: _leftOpen ? 0 : -pw,
              top: 0, bottom: 0,
              width: pw,
              child: _leftOpen ? _buildMemoryPanel() : const SizedBox.shrink(),
            ),

            // ── Right panel — Settings (swipe left) ───────────────────────
            AnimatedPositioned(
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOutCubic,
              right: _rightOpen ? 0 : -pw,
              top: 0, bottom: 0,
              width: pw,
              child: _buildSettingsPanel(),
            ),
          ],
        ),
      ),
        );
      },
    );
  }

  Future<void> _openPartnerProfile() async {
    final res = await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PartnerProfileScreen(
          partnerId: widget.partnerId,
          partnerName: widget.partnerName,
          isOnline: _isOnline,
          messages: _messages,
          memories: _sharedMemories,
        ),
      ),
    );

    if (_myId != null) {
      final pairStatus = await ApiService.getPairStatus(_myId!, token: _userToken);
      if (pairStatus != null && pairStatus['connected'] == false && mounted) {
        await _handlePartnerDisconnected();
        return;
      }
    }

    if (res == 'open_search' && mounted) {
      _startSearch();
    }
    _loadPartnerProfile();
  }

  // ── Search Logic ─────────────────────────────────────────────────────────
  void _startSearch() {
    setState(() {
      _isSearching = true;
      _searchQuery = '';
      _matchingMessageIds.clear();
      _currentMatchIndex = 0;
    });
    _searchCtrl.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isSearching) _searchFocusNode.requestFocus();
    });
  }

  void _closeSearch() {
    setState(() {
      _isSearching = false;
      _searchQuery = '';
      _matchingMessageIds.clear();
      _currentMatchIndex = 0;
    });
    _searchCtrl.clear();
    _searchFocusNode.unfocus();
  }

  void _onSearchQueryChanged(String text) {
    setState(() {
      _searchQuery = text.trim().toLowerCase();
      _matchingMessageIds.clear();
      _currentMatchIndex = 0;
      _refreshSearchMatches();
    });
    _scrollToMatch();
  }

  void _refreshSearchMatches() {
    if (_searchQuery.isEmpty) return;
    final selected = _matchingMessageIds.elementAtOrNull(_currentMatchIndex);
    _matchingMessageIds = _messages.where((message) =>
        message.id > 0 && !_deletedIds.contains(message.id) &&
        message.content.toLowerCase().contains(_searchQuery))
        .map((message) => message.id).toList();
    final index = _matchingMessageIds.indexOf(selected ?? 0);
    _currentMatchIndex = index < 0 ? 0 : index;
  }

  void _nextMatch() {
    if (_matchingMessageIds.isEmpty) return;
    setState(() {
      _currentMatchIndex = (_currentMatchIndex + 1) % _matchingMessageIds.length;
    });
    _scrollToMatch();
  }

  void _prevMatch() {
    if (_matchingMessageIds.isEmpty) return;
    setState(() {
      _currentMatchIndex =
          (_currentMatchIndex - 1 + _matchingMessageIds.length) % _matchingMessageIds.length;
    });
    _scrollToMatch();
  }

  void _scrollToMatch() {
    if (_matchingMessageIds.isEmpty) return;
    final id = _matchingMessageIds[_currentMatchIndex];
    final message = _messages.where((message) => message.id == id).firstOrNull;
    if (message != null) _setHistoryAnchor(message);
  }

  Widget _buildKeyChangedBanner(AppTheme theme) {
    if (!E2EEService.hasKeyChangedRecently(widget.partnerId)) {
      return const SizedBox.shrink();
    }
    return Container(
      key: const Key('key_changed_banner'),
      width: double.infinity,
      color: Colors.amber.shade900.withOpacity(0.9),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          const Icon(Icons.warning_amber_rounded, color: Colors.white, size: 20),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              "Safety number changed. Verify.",
              style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          ElevatedButton(
            key: const Key('key_changed_verify_button'),
            onPressed: () async {
              await EncryptionVerificationModal.show(
                context,
                partnerId: widget.partnerId,
                partnerName: widget.partnerName,
                partnerPubKey: _partnerPubKey,
              );
              final v = await E2EEService.isPartnerVerified(widget.partnerId);
              if (mounted) {
                setState(() => _isPartnerVerified = v);
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: Colors.black87,
              elevation: 0,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              minimumSize: Size.zero,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
            ),
            child: const Text(
              "Verify",
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  // ── App Bar ───────────────────────────────────────────────────────────────
  Widget _buildConnectionBanner() => Material(
    color: _surf,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Icon(Icons.cloud_off_outlined, color: _sub, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Text(
                _messages.isEmpty ? 'Could not connect' : 'Offline · Showing saved messages',
                style: TextStyle(color: _text),
              ),
            ),
          ),
          TextButton(
            onPressed: () => _syncMessagesLive(refreshCalls: true),
            child: const Text('Reconnect'),
          ),
        ],
      ),
    ),
  );

  Widget _buildAppBar() {
    if (_isSearching) {
      return _buildSearchBarAppBar();
    }
    final theme = context.appTheme;

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      decoration: BoxDecoration(
        color: theme.surface,
        border: Border(bottom: BorderSide(color: theme.divider, width: 1)),
      ),
      child: Row(
        children: [
          // Clickable Partner Profile Header Area (Avatar + Name + Status)
          Expanded(
            child: InkWell(
              onTap: _openPartnerProfile,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                child: Row(
                  children: [
                    AppAvatar(
                      size: 38,
                      name: widget.partnerName,
                      imageUrl: _partnerAvatarUrl != null && _partnerAvatarUrl!.isNotEmpty
                          ? (_partnerAvatarUrl!.startsWith('http')
                              ? _partnerAvatarUrl!
                              : '${ApiService.baseUrl}${_partnerAvatarUrl!.startsWith('/') ? '' : '/'}$_partnerAvatarUrl')
                          : null,
                      isOnline: _isOnline,
                      showOnlineIndicator: true,
                    ),
                    const SizedBox(width: 10),
                    // Name + online status
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  widget.partnerName,
                                  style: TextStyle(
                                    fontFamily: 'Inter',
                                    color: theme.textPrimary,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: -0.2,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (_partnerPubKey != null && _partnerPubKey!.isNotEmpty) ...[
                                const SizedBox(width: 5),
                                GestureDetector(
                                  onTap: () async {
                                    await EncryptionVerificationModal.show(
                                      context,
                                      partnerId: widget.partnerId,
                                      partnerName: widget.partnerName,
                                      partnerPubKey: _partnerPubKey,
                                    );
                                    final v = await E2EEService.isPartnerVerified(widget.partnerId);
                                    if (mounted) setState(() => _isPartnerVerified = v);
                                  },
                                  child: Tooltip(
                                    message: _isPartnerVerified
                                        ? "Verified E2EE Session"
                                        : "End-to-End Encrypted (Tap to verify)",
                                    child: Icon(
                                      _isPartnerVerified ? Icons.verified_user_rounded : Icons.lock_rounded,
                                      color: _isPartnerVerified ? theme.success : theme.textTertiary,
                                      size: 13,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Text(
                              _isPartnerTyping
                                  ? 'Typing…'
                                  : (_isOnline ? 'Online' : 'Offline'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'Inter',
                                color: _isPartnerTyping
                                    ? (theme.isDark ? theme.accentBright : theme.accentFill)
                                    : (_isOnline ? theme.success : theme.textTertiary),
                                fontSize: 11,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // 1. Video call
          IconButton(
            icon: Icon(Icons.videocam_rounded, color: theme.textSecondary, size: 22),
            splashRadius: 20,
            tooltip: "Video Call",
            onPressed: () {
              CallService.startCall(
                context: context,
                partnerId: widget.partnerId,
                partnerName: widget.partnerName,
                callType: 'video',
              ).then((_) => _loadMessages());
            },
          ),
          // 2. Voice call
          IconButton(
            icon: Icon(Icons.call_rounded, color: theme.textSecondary, size: 20),
            splashRadius: 20,
            tooltip: "Voice Call",
            onPressed: () {
              CallService.startCall(
                context: context,
                partnerId: widget.partnerId,
                partnerName: widget.partnerName,
                callType: 'voice',
              ).then((_) => _loadMessages());
            },
          ),
          // 3. Search Button
          IconButton(
            icon: Icon(Icons.search_rounded, color: theme.textSecondary, size: 20),
            splashRadius: 20,
            tooltip: "Search Messages",
            onPressed: _startSearch,
          ),
          // 4. Passcode Lock Button
          const PasscodeLockButton(),
          PopupMenuButton<VoidCallback>(
            tooltip: 'Chat menu',
            onSelected: (action) => action(),
            itemBuilder: (_) => [
              PopupMenuItem(value: _openLeft, child: const Text('Memories')),
              PopupMenuItem(value: _openGallery, child: const Text('Shared gallery')),
              PopupMenuItem(value: _openRight, child: const Text('Settings')),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBarAppBar() {
    final totalMatches = _matchingMessageIds.length;
    final matchText = _searchQuery.isEmpty
        ? ""
        : (totalMatches > 0
            ? "${_currentMatchIndex + 1}/$totalMatches"
            : "No matches");

    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      decoration: BoxDecoration(
        color: _surf,
        border: Border(bottom: BorderSide(color: _border)),
      ),
      child: Row(
        children: [
          IconButton(
            icon: Icon(Icons.arrow_back_rounded, color: _text, size: 22),
            onPressed: _closeSearch,
            tooltip: 'Close search',
          ),
          Expanded(
            child: TextField(
              controller: _searchCtrl,
              focusNode: _searchFocusNode,
              onChanged: _onSearchQueryChanged,
              style: TextStyle(color: _text, fontSize: 16),
              decoration: InputDecoration(
                hintText: "Search messages...",
                hintStyle: TextStyle(color: _sub, fontSize: 15),
                border: InputBorder.none,
                focusedBorder: InputBorder.none,
                enabledBorder: InputBorder.none,
                isDense: true,
              ),
            ),
          ),
          if (_searchQuery.isNotEmpty) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: totalMatches > 0 ? _rose.withOpacity(0.18) : Colors.redAccent.withOpacity(0.12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                matchText,
                style: TextStyle(
                  color: totalMatches > 0 ? _rose : Colors.redAccent,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            IconButton(
              icon: Icon(Icons.keyboard_arrow_up_rounded, color: totalMatches > 0 ? _text : _sub, size: 24),
              onPressed: totalMatches > 0 ? _prevMatch : null,
              tooltip: 'Previous match',
            ),
            IconButton(
              icon: Icon(Icons.keyboard_arrow_down_rounded, color: totalMatches > 0 ? _text : _sub, size: 24),
              onPressed: totalMatches > 0 ? _nextMatch : null,
              tooltip: 'Next match',
            ),
            IconButton(
              icon: Icon(Icons.close_rounded, color: _sub, size: 20),
              onPressed: () {
                _searchCtrl.clear();
                _onSearchQueryChanged('');
              },
            ),
          ],
        ],
      ),
    );
  }

  // ── Message List ──────────────────────────────────────────────────────────
  List<Message> get _visibleMessages => [
    ..._messages.where((m) => !_deletedIds.contains(m.id)),
    ..._outbox.values.map((pending) => pending.message),
  ];

  Widget _buildChatHistory() {
    return Stack(
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (_) {
            _scheduleLatestPositionUpdate();
            return false;
          },
          child: _buildMsgList(),
        ),
        if (!_loading && !_isSearching)
          PositionedDirectional(
            end: 14,
            bottom: 12,
            child: ValueListenableBuilder<bool>(
              valueListenable: _awayFromLatest,
              builder: (context, away, _) {
                if ((!away && _unseenMessages == 0) ||
                    (_messages.isEmpty && _outbox.isEmpty)) {
                  return const SizedBox.shrink();
                }
                return FilledButton.tonalIcon(
                  onPressed: _jumpToLatest,
                  icon: const Icon(Icons.keyboard_arrow_down_rounded),
                  label: Text(switch (_unseenMessages) {
                    0 => 'Latest',
                    1 => '1 new message',
                    final count => '$count new messages',
                  }),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _buildMsgList() {
    final visible = _visibleMessages;
    if (_loading) {
      return Center(child: CircularProgressIndicator(color: _rose, strokeWidth: 2));
    }
    if (visible.isEmpty) {
      if (_chatOffline) return const SizedBox.expand();
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.chat_bubble_outline_rounded, size: 44, color: _sub.withValues(alpha: 0.6)),
            const SizedBox(height: 12),
            Text('No messages yet', style: TextStyle(color: _text, fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text('Send the first message', style: TextStyle(color: _sub, fontSize: 13)),
          ],
        ),
      );
    }

    // Keep the viewport anchored between two lazy lists. New messages grow
    // below the anchor without shifting rows above it.
    final anchor = _historyAnchor ?? visible.last;
    var split = visible.indexWhere((message) => message.id == anchor.id);
    if (split < 0) {
      split = visible.indexWhere((message) => !message.createdAt.isBefore(anchor.createdAt));
    }
    if (split < 0) split = visible.length - 1;
    final indices = {for (var i = 0; i < visible.length; i++) visible[i].id: i};
    const center = ValueKey('chat-history-anchor');

    Widget messageRow(int index) {
      final msg = visible[index];
      final showDate = index == 0 || !_sameDay(visible[index - 1].createdAt, msg.createdAt);
      return IndexedSemantics(
        key: ValueKey(msg.id),
        index: index,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (showDate) _dateSep(msg.createdAt),
            _msgBubble(msg, msg.senderId == _myId),
          ],
        ),
      );
    }

    return CustomScrollView(
      key: const ValueKey('chat-history'),
      controller: _scrollCtrl,
      reverse: true,
      center: center,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      semanticChildCount: visible.length,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          sliver: SliverList.builder(
            itemCount: visible.length - split - 1,
            addSemanticIndexes: false,
            findChildIndexCallback: (key) {
              final index = indices[(key as ValueKey<int>).value];
              return index != null && index > split ? index - split - 1 : null;
            },
            itemBuilder: (_, index) => messageRow(split + index + 1),
          ),
        ),
        SliverPadding(
          key: center,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          sliver: SliverList.builder(
            itemCount: split + 1,
            addSemanticIndexes: false,
            findChildIndexCallback: (key) {
              final index = indices[(key as ValueKey<int>).value];
              return index != null && index <= split ? split - index : null;
            },
            itemBuilder: (_, index) => messageRow(split - index),
          ),
        ),
      ],
    );
  }

  Widget _dateSep(DateTime dt) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 16),
    child: Row(children: [
      Expanded(child: Divider(color: _border, height: 1)),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Text(_fmtDateLabel(dt),
            style: TextStyle(color: _sub, fontSize: 11, fontWeight: FontWeight.w600)),
      ),
      Expanded(child: Divider(color: _border, height: 1)),
    ]),
  );

  Widget _buildHighlightedText(String text, String query, TextStyle baseStyle) {
    if (query.isEmpty) {
      return Text(text, style: baseStyle);
    }
    final lowerText = text.toLowerCase();
    final lowerQuery = query.toLowerCase();
    if (!lowerText.contains(lowerQuery)) {
      return Text(text, style: baseStyle);
    }

    List<TextSpan> spans = [];
    int start = 0;
    int indexOfMatch;

    while ((indexOfMatch = lowerText.indexOf(lowerQuery, start)) != -1) {
      if (indexOfMatch > start) {
        spans.add(TextSpan(text: text.substring(start, indexOfMatch), style: baseStyle));
      }
      spans.add(
        TextSpan(
          text: text.substring(indexOfMatch, indexOfMatch + query.length),
          style: baseStyle.copyWith(
            backgroundColor: Colors.amberAccent,
            color: Colors.black,
            fontWeight: FontWeight.bold,
          ),
        ),
      );
      start = indexOfMatch + query.length;
    }

    if (start < text.length) {
      spans.add(TextSpan(text: text.substring(start), style: baseStyle));
    }

    return RichText(text: TextSpan(children: spans));
  }

  Widget _msgBubble(Message msg, bool isMe) {
    final pending = _outbox[msg.id];
    if (pending == null && msg.content.startsWith("CALL_LOG:")) {
      return _buildCallLogBubble(msg, isMe);
    }
    final reaction = _reactions[msg.id];
    final theme = context.appTheme;
    final screenWidth = MediaQuery.of(context).size.width;
    final maxBubbleWidth = screenWidth * 0.78;

    final isSearchMatch = _matchingMessageIds.elementAtOrNull(_currentMatchIndex) == msg.id;
    return GestureDetector(
      onLongPress: pending == null ? () => _showMsgOptions(msg) : null,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Column(
          crossAxisAlignment: isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            // Bubble
            Align(
              alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                margin: EdgeInsets.only(
                  bottom: 2,
                  left: isMe ? 48 : 0,
                  right: isMe ? 0 : 48,
                ),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                decoration: BoxDecoration(
                  color: isMe ? theme.bubbleSent : theme.bubbleReceived,
                  borderRadius: BorderRadius.only(
                    topLeft: const Radius.circular(16),
                    topRight: const Radius.circular(16),
                    bottomLeft: Radius.circular(isMe ? 16 : 4),
                    bottomRight: Radius.circular(isMe ? 4 : 16),
                  ),
                  border: isSearchMatch
                      ? Border.all(color: theme.focusRing, width: 2)
                      : (isMe ? null : Border.all(color: theme.border)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (msg.mediaAttachments.isNotEmpty)
                      ...msg.mediaAttachments.map((media) => ChatMediaBubble(
                            key: ValueKey(media.id),
                            media: media,
                            token: _userToken,
                            isMe: isMe,
                          )),
                    if (msg.content.isNotEmpty)
                      _buildHighlightedText(
                        msg.content,
                        _searchQuery,
                        TextStyle(
                          fontFamily: 'Inter',
                          color: msg.content.startsWith("🔒")
                              ? (isMe ? Colors.white70 : theme.textSecondary)
                              : (isMe ? theme.onBubbleSent : theme.onBubbleReceived),
                          fontSize: msg.content.startsWith("🔒") ? 13 : 15,
                          fontStyle: msg.content.startsWith("🔒") ? FontStyle.italic : FontStyle.normal,
                          height: 1.4,
                        ),
                      ),
                    const SizedBox(height: 4),
                    // Timestamp & Edited indicator
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 3,
                      children: [
                        if (msg.isEdited) ...[
                          Icon(
                            Icons.edit_rounded,
                            size: 10,
                            color: isMe ? Colors.white.withOpacity(0.7) : theme.textTertiary,
                          ),
                          const SizedBox(width: 2),
                          Text(
                            "edited",
                            style: TextStyle(
                              fontFamily: 'Inter',
                              color: isMe ? Colors.white.withOpacity(0.7) : theme.textTertiary,
                              fontSize: 10,
                              fontStyle: FontStyle.italic,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const SizedBox(width: 4),
                        ],
                        Text(
                          _fmtTime(msg.createdAt),
                          style: TextStyle(
                            fontFamily: 'Inter',
                            color: isMe ? Colors.white.withOpacity(0.7) : theme.textTertiary,
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        if (isMe && pending?.failed != true)
                          Text(
                            pending == null ? 'Sent' : 'Sending…',
                            style: TextStyle(color: theme.onBubbleSent, fontSize: 11),
                          ),
                      ],
                    ),
                    if (pending?.failed == true)
                      TextButton(
                        onPressed: _isSending ? null : () => _deliverMessage(pending!),
                        child: Text('Tap to retry', style: TextStyle(color: theme.onBubbleSent)),
                      ),
                  ],
                ),
              ),
            ),
            // Reaction bubble
            if (reaction != null)
              Align(
                alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  margin: EdgeInsets.only(
                    bottom: 6,
                    top: 2,
                    right: isMe ? 6 : 0,
                    left: isMe ? 0 : 6,
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: theme.surfaceRaised,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: theme.border, width: 1),
                  ),
                  child: Text(reaction, style: const TextStyle(fontSize: 14)),
                ),
              ),
            if (reaction == null) const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }

  Widget _buildCallLogBubble(Message msg, bool isMe) {
    Map<String, dynamic> data = {};
    try {
      final raw = msg.content.substring("CALL_LOG:".length);
      data = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {}

    final callType = (data['call_type'] as String?) ?? 'voice';
    final status = (data['status'] as String?) ?? 'ended';
    final durationSecs = (data['duration_seconds'] as int?) ?? 0;
    final isVideo = callType == 'video';

    final bool isMissed = (status == 'missed' || status == 'rejected');
    final bool isAnswered = status == 'ongoing' || status == 'ended';

    String title;
    String subtitle;

    if (isMe) {
      if (isAnswered && durationSecs > 0) {
        title = isVideo ? "Outgoing video call" : "Outgoing voice call";
        subtitle = "${_fmtCallDuration(durationSecs)} • ${_fmtTime(msg.createdAt)}";
      } else {
        title = isVideo ? "Cancelled video call" : "Cancelled voice call";
        subtitle = "Cancelled • ${_fmtTime(msg.createdAt)}";
      }
    } else {
      if (isAnswered && durationSecs > 0) {
        title = isVideo ? "Incoming video call" : "Incoming voice call";
        subtitle = "${_fmtCallDuration(durationSecs)} • ${_fmtTime(msg.createdAt)}";
      } else {
        title = isVideo ? "Missed video call" : "Missed voice call";
        subtitle = "Missed • ${_fmtTime(msg.createdAt)}";
      }
    }

    final theme = context.appTheme;
    final durationStr = (isAnswered && durationSecs > 0) ? _fmtCallDuration(durationSecs) : null;

    return SystemEventRow(
      icon: isMissed && !isMe
          ? Icons.call_missed_rounded
          : (isVideo ? Icons.videocam_rounded : (isMe ? Icons.call_made_rounded : Icons.call_received_rounded)),
      iconColor: isMissed && !isMe
          ? theme.danger
          : (isAnswered && durationSecs > 0 ? (theme.isDark ? theme.accentBright : theme.accentFill) : theme.textTertiary),
      text: title,
      duration: durationStr,
      time: _fmtTime(msg.createdAt),
      onTap: () {
        if (!isMe && isMissed) {
          CallService.startCall(
            context: context,
            partnerId: widget.partnerId,
            partnerName: widget.partnerName,
            callType: isVideo ? 'video' : 'voice',
          ).then((_) => _loadMessages());
        } else {
          _showCallLogOptions(msg, isMe, title, subtitle, isVideo);
        }
      },
      onLongPress: () => _showCallLogOptions(msg, isMe, title, subtitle, isVideo),
    );
  }

  void _showCallLogOptions(
    Message msg,
    bool isMe,
    String title,
    String subtitle,
    bool isVideo,
  ) {
    showModalBottomSheet(
      context: context,
      backgroundColor: _surf,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Handle bar
            Center(
              child: Container(
                width: 38,
                height: 4,
                margin: const EdgeInsets.only(bottom: 16),
                decoration: BoxDecoration(
                  color: _sub.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),

            // Call Summary Card
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _bg,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: _border),
              ),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: _rose.withValues(alpha: 0.15),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      isVideo ? Icons.videocam_rounded : Icons.call_rounded,
                      color: _rose,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            color: _text,
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: TextStyle(
                            color: _sub,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),

            // Actions
            _sheetAction(ctx, isVideo ? Icons.videocam_rounded : Icons.call_rounded, 'Call Back', () {
              CallService.startCall(
                context: context,
                partnerId: widget.partnerId,
                partnerName: widget.partnerName,
                callType: isVideo ? 'video' : 'voice',
              ).then((_) => _loadMessages());
            }, color: _rose),

            _sheetAction(
              ctx,
              Icons.delete_outline_rounded,
              'Delete for me',
              () => _deleteEntry(msg, forEveryone: false),
              color: Colors.redAccent,
            ),

            _sheetAction(
              ctx,
              Icons.delete_forever_rounded,
              'Delete for everyone',
              () => _deleteEntry(msg, forEveryone: true),
              color: Colors.redAccent,
            ),
          ],
        ),
      ),
    );
  }

  String _fmtCallDuration(int seconds) {
    if (seconds <= 0) return "0s";
    final m = seconds ~/ 60;
    final s = seconds % 60;
    if (m > 0) {
      return "${m}m ${s}s";
    }
    return "${s}s";
  }


  // ── Context Bar (reply / edit indicator) ──────────────────────────────────
  Widget _buildContextBar() {
    final isEditing = _editingMsg != null;
    final previewText = isEditing ? _editingMsg!.content : _replyingTo!.content;
    final label = isEditing
        ? 'Editing message'
        : 'Replying to ${_replyingTo!.senderId == _myId ? 'yourself' : widget.partnerName}';

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
      decoration: BoxDecoration(
        color: _surf,
        border: Border(top: BorderSide(color: _border)),
      ),
      child: Row(
        children: [
          Container(
            width: 3, height: 38,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              gradient: LinearGradient(
                colors: [_rose, _violet],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(label, style: TextStyle(color: _rose, fontSize: 11, fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(previewText,
                    style: TextStyle(color: _sub, fontSize: 12),
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          GestureDetector(
            onTap: () {
              final wasEditing = _editingMsg != null;
              setState(() { _replyingTo = null; _editingMsg = null; });
              if (wasEditing) _restoreComposerDraft();
            },
            child: Icon(Icons.close_rounded, color: _sub, size: 20),
          ),
        ],
      ),
    );
  }

  Widget _buildInlineSendErrorBar(AppTheme theme) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.redAccent.withOpacity(0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.redAccent.withOpacity(0.35)),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline_rounded, color: Colors.redAccent, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _sendErrorMessage ?? "Encryption failed. Message not sent.",
              style: const TextStyle(color: Colors.redAccent, fontSize: 13, fontWeight: FontWeight.w500),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close_rounded, color: Colors.redAccent, size: 16),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            splashRadius: 16,
            onPressed: () => setState(() => _sendErrorMessage = null),
          ),
        ],
      ),
    );
  }

  // ── Input Bar ─────────────────────────────────────────────────────────────
  Widget _buildInputBar() {
    final theme = context.appTheme;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 300),
      padding: const EdgeInsets.fromLTRB(10, 8, 12, 14),
      decoration: BoxDecoration(
        color: theme.surface,
        border: Border(top: BorderSide(color: theme.divider, width: 1)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_sendErrorMessage != null) _buildInlineSendErrorBar(theme),
          if (_selectedImage != null || _selectedFileName != null)
            _buildMediaPreviewBar(),
          if (_isRecording)
            Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Row(
                children: [
                  // Cancel / Delete Recording button
                  GestureDetector(
                    onTap: _cancelRecording,
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: theme.danger.withValues(alpha: 0.12),
                        shape: BoxShape.circle,
                        border: Border.all(color: theme.danger.withValues(alpha: 0.3), width: 1),
                      ),
                      child: Icon(Icons.delete_outline_rounded, color: theme.danger, size: 22),
                    ),
                  ),
                  const SizedBox(width: 10),

                  // Recording Indicator, Elapsed Duration, and Animated Waveform
                  Expanded(
                    child: Container(
                      height: 40,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        color: theme.surfaceRaised,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: theme.border, width: 1),
                      ),
                      child: Row(
                        children: [
                          AnimatedBuilder(
                            animation: _pulseCtrl,
                            builder: (context, child) {
                              return Container(
                                width: 10,
                                height: 10,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: theme.danger.withValues(alpha: 0.3 + 0.7 * _pulseCtrl.value),
                                  boxShadow: [
                                    BoxShadow(
                                      color: theme.danger.withValues(alpha: 0.4 * _pulseCtrl.value),
                                      blurRadius: 6,
                                      spreadRadius: 1,
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 10),
                          Text(
                            _formatVoiceDuration(Duration(seconds: _recordDuration)),
                            style: TextStyle(
                              fontFamily: 'Inter',
                              color: theme.textPrimary,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                              children: List.generate(14, (index) {
                                final factor = ((index % 3 + 1) * 0.3 + (_recordDuration % 2 == 0 ? 0.3 : 0.1)).clamp(0.2, 1.0);
                                final barHeight = 4.0 + (factor * 18.0);
                                return Container(
                                  width: 2.5,
                                  height: barHeight,
                                  decoration: BoxDecoration(
                                    color: theme.accentFill.withValues(alpha: 0.35 + 0.65 * factor),
                                    borderRadius: BorderRadius.circular(2),
                                  ),
                                );
                              }),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),

                  // Send Voice Note button
                  GestureDetector(
                    onTap: _stopAndSendRecording,
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: theme.accentFill,
                        boxShadow: [
                          BoxShadow(
                            color: theme.accentFill.withValues(alpha: 0.35),
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Icon(Icons.arrow_upward_rounded, color: theme.onAccent, size: 20),
                    ),
                  ),
                ],
              ),
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                // Clean Paperclip Attachment Button
                IconButton(
                  icon: Icon(Icons.attach_file_rounded, color: theme.textSecondary, size: 22),
                  onPressed: _showAttachmentSheet,
                  splashRadius: 22,
                ),
                Expanded(
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    decoration: BoxDecoration(
                      color: theme.surfaceRaised,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: theme.border, width: 1),
                    ),
                    child: TextField(
                      controller: _msgCtrl,
                      style: TextStyle(
                        fontFamily: 'Inter',
                        color: theme.textPrimary,
                        fontSize: 15,
                      ),
                      maxLines: 4,
                      minLines: 1,
                      cursorColor: theme.focusRing,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: InputDecoration(
                        hintText: _editingMsg != null
                            ? 'Edit message…'
                            : (_selectedImage != null || _selectedFileName != null
                                ? 'Add caption…'
                                : 'Send a message…'),
                        hintStyle: TextStyle(
                          fontFamily: 'Inter',
                          color: theme.textTertiary,
                          fontSize: 14,
                        ),
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (!_hasInputText && _selectedImage == null && _selectedFileName == null && _editingMsg == null)
                  IconButton(
                    tooltip: 'Record voice note',
                    onPressed: _isSending ? null : _startRecording,
                    style: IconButton.styleFrom(
                      backgroundColor: theme.surfaceRaised,
                      side: BorderSide(color: theme.border),
                    ),
                    icon: Icon(
                        Icons.mic_rounded,
                        color: theme.accentFill,
                        size: 22,
                    ),
                  )
                else
                  // Send / Edit Button
                  IconButton(
                    tooltip: _editingMsg != null ? 'Save edit' : 'Send message',
                    onPressed: _isSending ? null : _sendMessage,
                    style: IconButton.styleFrom(
                      backgroundColor: theme.accentFill,
                      disabledBackgroundColor: theme.surfaceRaised,
                    ),
                    icon: _isSending
                        ? SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(color: theme.accentFill, strokeWidth: 2),
                          )
                        : Icon(
                            _editingMsg != null ? Icons.check_rounded : Icons.arrow_upward_rounded,
                            color: theme.onAccent,
                            size: 20,
                          ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  // ── Options Bottom Sheet ───────────────────────────────────────────────────
  Widget _optionsSheet(BuildContext ctx, Message msg, bool isMe) {
    return Container(
      decoration: BoxDecoration(
        color: _surf,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      padding: EdgeInsets.fromLTRB(20, 14, 20, MediaQuery.of(ctx).viewInsets.bottom + 28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Handle
          Center(
            child: Container(
              width: 40, height: 4,
              decoration: BoxDecoration(color: _border, borderRadius: BorderRadius.circular(2)),
            ),
          ),
          const SizedBox(height: 14),
          // Preview
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: _bg,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: _border),
            ),
            child: Text(msg.content,
                style: TextStyle(color: _sub, fontSize: 13, height: 1.4),
                maxLines: 3, overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(height: 14),
          // Emoji row
          Container(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            decoration: BoxDecoration(
              color: _bg,
              borderRadius: BorderRadius.circular(50),
              border: Border.all(color: _border),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: ['❤️', '😂', '😮', '😢', '👍', '🔥'].map((e) {
                final sel = _reactions[msg.id] == e;
                return GestureDetector(
                  onTap: () {
                    setState(() => sel ? _reactions.remove(msg.id) : _reactions[msg.id] = e);
                    Navigator.pop(ctx);
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: sel ? _rose.withOpacity(0.20) : Colors.transparent,
                    ),
                    child: Text(e, style: const TextStyle(fontSize: 26)),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 6),
          // Actions
          _sheetAction(ctx, Icons.reply_rounded, 'Reply', () {
            final wasEditing = _editingMsg != null;
            setState(() { _replyingTo = msg; _editingMsg = null; });
            if (wasEditing) _restoreComposerDraft();
            _msgCtrl.selection = TextSelection.fromPosition(TextPosition(offset: _msgCtrl.text.length));
          }),
          if (isMe && msg.mediaAttachments.isEmpty && DateTime.now().toUtc().difference(msg.createdAt.toUtc()).inSeconds < 900)
            _sheetAction(ctx, Icons.edit_rounded, 'Edit', () {
              setState(() { _editingMsg = msg; _replyingTo = null; _msgCtrl.text = msg.content; });
              _msgCtrl.selection = TextSelection.fromPosition(TextPosition(offset: _msgCtrl.text.length));
            }),
          _sheetAction(
            ctx,
            Icons.delete_outline_rounded,
            'Delete for me',
            () => _deleteEntry(msg, forEveryone: false),
            color: Colors.redAccent,
          ),
          _sheetAction(
            ctx,
            Icons.delete_forever_rounded,
            'Delete for everyone',
            () => _deleteEntry(msg, forEveryone: true),
            color: Colors.redAccent,
          ),
        ],
      ),
    );
  }

  Widget _sheetAction(BuildContext ctx, IconData icon, String label, VoidCallback action, {Color? color}) {
    final c = color ?? _text;
    return InkWell(
      onTap: () { Navigator.pop(ctx); action(); },
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
        child: Row(
          children: [
            Container(
              width: 42, height: 42,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: (color ?? _rose).withOpacity(0.12),
              ),
              child: Icon(icon, color: color ?? _rose, size: 20),
            ),
            const SizedBox(width: 14),
            Text(label, style: TextStyle(color: c, fontSize: 15, fontWeight: FontWeight.w600)),
          ],
        ),
      ),
    );
  }

  // ── Diary & Memories Logic ────────────────────────────────────────────────
  Future<void> _loadMemories() async {
    setState(() => _loadingMemories = true);
    try {
      final token = await Session.getToken() ?? _userToken;
      final raw = await ApiService.getPairMemories(widget.partnerId, token: token);
      final rawList = raw.map((e) => DiaryMemoryItem.fromJson(e)).toList();

      final effectivePartnerKey = _partnerPubKey ?? await E2EEService.getPartnerPublicKey(widget.partnerId, token: token);

      final decryptedList = <DiaryMemoryItem>[];
      for (final m in rawList) {
        if (m.isEncrypted && m.contentNonce != null && effectivePartnerKey != null && effectivePartnerKey.isNotEmpty) {
          final dec = await E2EEService.decryptTimelineContent(
            ciphertextBase64: m.content,
            nonceBase64: m.contentNonce!,
            remotePublicKeyBase64: effectivePartnerKey,
          );
          decryptedList.add(m.copyWith(content: dec));
        } else {
          decryptedList.add(m);
        }
      }

      if (mounted) {
        setState(() {
          _sharedMemories = decryptedList;
          _loadingMemories = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loadingMemories = false);
    }
  }

  String _formatDateYMD(DateTime dt) =>
      "${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}";

  Future<void> _deleteMemory(int memoryId) async {
    HapticFeedback.lightImpact();
    final ok = await ApiService.deleteDiaryMemory(memoryId, token: _userToken);
    if (ok && mounted) {
      setState(() {
        _sharedMemories.removeWhere((m) => m.id == memoryId);
      });
      _toast("Memory deleted");
    }
  }

  void _openMemoryImageFullScreen(DiaryMemoryItem memory) {
    if (memory.fullImageUrl == null) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black54,
            iconTheme: const IconThemeData(color: Colors.white),
            title: Text(
              "Memory • ${memory.entryDate}",
              style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ),
          body: Center(
            child: InteractiveViewer(
              minScale: 0.8,
              maxScale: 4.0,
              child: TimelineMemoryImage(
                memory: memory,
                partnerPublicKey: _partnerPubKey,
                token: _userToken,
                fit: BoxFit.contain,
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ── Memory / Calendar / Diary Drawer Panel ─────────────────────────────────
  Widget _buildMemoryPanel() {
    return TimelineDrawer(
      memories: _sharedMemories,
      isLoading: _loadingMemories,
      selectedDate: _selDate,
      partnerPublicKey: _partnerPubKey,
      token: _userToken,
      onSelectDate: (d) => setState(() => _selDate = d),
      onRefresh: () {
        _loadMemories();
        _toast("Refreshed timeline entries");
      },
      onClose: _closeAll,
      onSaveMemory: (content, mood, photo) async {
        final targetDate = _selDate ?? DateTime.now();
        final dateStr = _formatDateYMD(targetDate);
        HapticFeedback.mediumImpact();

        final effectivePartnerKey = _partnerPubKey ?? await E2EEService.getPartnerPublicKey(widget.partnerId, token: _userToken);

        if (effectivePartnerKey == null || effectivePartnerKey.isEmpty) {
          if (mounted) _toast("Partner security key unavailable. Cannot encrypt timeline entry.", isError: true);
          return;
        }

        final encContent = await E2EEService.encryptTimelineContent(content, effectivePartnerKey);
        if (encContent == null) {
          if (mounted) _toast("Encryption failed for timeline content", isError: true);
          return;
        }

        File? encPhotoFile;
        String? photoNonce;
        if (photo != null && await photo.exists()) {
          final photoBytes = await photo.readAsBytes();
          final encPhoto = await E2EEService.encryptTimelinePhoto(photoBytes, effectivePartnerKey);
          if (encPhoto == null) {
            if (mounted) _toast("Encryption failed for timeline photo", isError: true);
            return;
          }
          final tempDir = Directory.systemTemp;
          final encPath = "${tempDir.path}/enc_mem_${DateTime.now().millisecondsSinceEpoch}.enc";
          encPhotoFile = File(encPath);
          await encPhotoFile.writeAsBytes(encPhoto.encryptedBytes);
          photoNonce = encPhoto.nonce;
        }

        try {
          final res = await ApiService.createDiaryMemory(
            partnerId: widget.partnerId,
            entryDate: dateStr,
            content: encContent.ciphertext,
            moodEmoji: mood,
            photo: encPhotoFile,
            isEncrypted: true,
            contentNonce: encContent.nonce,
            photoNonce: photoNonce,
            token: _userToken,
          );
          if (mounted) {
            if (res != null) {
              _toast("Saved encrypted memory for ${_fmtDateLabel(targetDate)}");
              await _loadMemories();
            } else {
              _toast("Failed to save memory entry", isError: true);
            }
          }
        } finally {
          if (encPhotoFile != null && encPhotoFile.existsSync()) {
            try { encPhotoFile.deleteSync(); } catch (_) {}
          }
        }
      },
      onDeleteMemory: _deleteMemory,
      partnerName: widget.partnerName,
      myId: _myId,
      onPhotoTap: _openMemoryImageFullScreen,
    );
  }

  // ── Settings & Navigation Drawer Panel ───────────────────────────────────
  Widget _buildSettingsPanel() {
    final theme = context.appTheme;

    return Material(
      color: theme.bg,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Top User Profile Header
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: theme.surface,
                border: Border(bottom: BorderSide(color: theme.border, width: 1)),
              ),
              child: Row(
                children: [
                  AppAvatar(
                    size: 44,
                    name: _myUsername.isNotEmpty ? _myUsername : 'User',
                    imageUrl: _myAvatarUrl != null && _myAvatarUrl!.isNotEmpty
                        ? (_myAvatarUrl!.startsWith('http')
                            ? _myAvatarUrl!
                            : "${ApiService.baseUrl}/${_myAvatarUrl!.startsWith('/') ? _myAvatarUrl!.substring(1) : _myAvatarUrl!}")
                        : null,
                    onTap: () async {
                      _closeAll();
                      await Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const ProfileScreen()),
                      );
                      _loadMyProfile();
                    },
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: GestureDetector(
                      onTap: () async {
                        _closeAll();
                        await Navigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => const ProfileScreen()),
                        );
                        _loadMyProfile();
                      },
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _myUsername.isNotEmpty ? _myUsername : 'My Profile',
                            style: TextStyle(
                              fontFamily: 'Inter',
                              color: theme.textPrimary,
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Edit profile & account',
                            style: TextStyle(
                              fontFamily: 'Inter',
                              color: theme.textTertiary,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close_rounded, color: theme.textSecondary, size: 22),
                    tooltip: 'Close',
                    onPressed: _closeAll,
                  ),
                ],
              ),
            ),

            // Scrollable grouped list
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 12),
                children: [
                  SectionGroup(
                    title: "Shared Space",
                    children: [
                      AppListTile(
                        leading: AppAvatar(
                          size: 36,
                          name: widget.partnerName,
                          imageUrl: _partnerAvatarUrl != null && _partnerAvatarUrl!.isNotEmpty
                              ? (_partnerAvatarUrl!.startsWith('http')
                                  ? _partnerAvatarUrl!
                                  : '${ApiService.baseUrl}${_partnerAvatarUrl!.startsWith('/') ? '' : '/'}$_partnerAvatarUrl')
                              : null,
                          isOnline: _isOnline,
                          showOnlineIndicator: true,
                        ),
                        title: widget.partnerName,
                        subtitle: _isOnline ? 'Active now' : 'Partner details & encryption',
                        showChevron: true,
                        onTap: () {
                          _closeAll();
                          _openPartnerProfile();
                        },
                      ),
                      AppListTile(
                        icon: Icons.photo_library_outlined,
                        title: "Shared Media Gallery",
                        subtitle: "Photos, videos, audio & files",
                        showChevron: true,
                        onTap: _openGallery,
                      ),
                    ],
                  ),
                  SectionGroup(
                    title: "Preferences",
                    children: [
                      AppListTile(
                        icon: Icons.palette_outlined,
                        title: "Appearance",
                        subtitle: "${theme.name} • ${theme.isDark ? 'Dark' : 'Light'}",
                        showChevron: true,
                        onTap: () {
                          _closeAll();
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const ThemeSelectionScreen(),
                            ),
                          );
                        },
                      ),
                      AppListTile(
                        icon: _notificationsEnabled
                            ? Icons.notifications_active_outlined
                            : Icons.notifications_off_outlined,
                        title: "Notifications",
                        subtitle: _notificationsEnabled ? 'Alerts active' : 'Alerts muted',
                        trailing: Switch.adaptive(
                          value: _notificationsEnabled,
                          activeColor: theme.accentFill,
                          onChanged: (val) => setState(() => _notificationsEnabled = val),
                        ),
                      ),
                    ],
                  ),
                  SectionGroup(
                    title: "Security & Privacy",
                    children: [
                      AppListTile(
                        icon: Icons.shield_outlined,
                        title: "Security & Lock",
                        subtitle: "Passcode, Biometrics & 2FA",
                        showChevron: true,
                        onTap: () {
                          _closeAll();
                          Navigator.push(
                            context,
                            MaterialPageRoute(builder: (_) => const SecurityScreen()),
                          );
                        },
                      ),
                      AppListTile(
                        icon: Icons.key_outlined,
                        title: "Change Password",
                        subtitle: "Update account password",
                        showChevron: true,
                        onTap: () {
                          _closeAll();
                          Navigator.push(
                            context,
                            MaterialPageRoute(builder: (_) => const ChangePasswordScreen()),
                          );
                        },
                      ),
                    ],
                  ),
                  if (ApiService.allowsDeveloperServer) SectionGroup(
                    title: "Network & Connection",
                    children: [
                      AppListTile(
                        icon: Icons.dns_outlined,
                        title: "Server Configuration",
                        subtitle: "IP, port & connection test",
                        showChevron: true,
                        onTap: () {
                          _closeAll();
                          ServerConfigDialog.show(context);
                        },
                      ),
                    ],
                  ),
                  SectionGroup(
                    children: [
                      AppListTile(
                        icon: Icons.logout_rounded,
                        title: "Sign Out",
                        isDestructive: true,
                        onTap: _showLogoutDialog,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Logout Dialog ─────────────────────────────────────────────────────────
  void _showLogoutDialog() {
    _closeAll();
    final theme = context.appTheme;
    Future.delayed(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: theme.surfaceRaised,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: theme.border, width: 1),
          ),
          title: Text(
            'Sign Out',
            style: TextStyle(
              fontFamily: 'Inter',
              color: theme.textPrimary,
              fontSize: 18,
              fontWeight: FontWeight.w600,
            ),
          ),
          content: Text(
            'Are you sure you want to sign out of TwoOfUs? Your local session will be closed.',
            style: TextStyle(
              fontFamily: 'Inter',
              color: theme.textSecondary,
              fontSize: 14,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(
                'Cancel',
                style: TextStyle(
                  fontFamily: 'Inter',
                  color: theme.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            AppButton(
              text: 'Sign Out',
              variant: AppButtonVariant.danger,
              size: AppButtonSize.compact,
              onPressed: () async {
                await Session.logout();
                if (mounted) {
                  Navigator.pushAndRemoveUntil(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const LoginScreen(),
                    ),
                    (route) => false,
                  );
                }
              },
            ),
          ],
        ),
      );
    });
  }
}

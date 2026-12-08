/// Fault injection, settable from CLI flags or changed while a test runs.
class SimFaults {
  /// Drop every PTP/IP connection this long after the first one opens (and
  /// again after each later reconnect when [dropRepeat]).
  Duration? dropAfter;
  bool dropRepeat = false;

  /// Every PTP response is held back this long.
  Duration responseDelay = Duration.zero;

  /// Property writes the camera refuses (access denied, 0x200F) or answers busy (0x2019).
  final Set<int> refuseProps = {};
  final Set<int> busyProps = {};

  /// The next N operations of any kind answer Device Busy (0x2019).
  int busyOps = 0;

  /// A shutter press is answered OK but the vendor event reports failure.
  bool shutterFails = false;

  /// How long autofocus takes to lock; null = never locks.
  Duration? afLockAfter = const Duration(milliseconds: 300);

  /// The live-view HTTP stream ends after this many frames.
  int? liveViewDropAfterFrames;

  /// FTP: pause between 16 KiB chunks (slow link), cut the data connection
  /// after this many bytes of a file (partial transfer), cut the control
  /// connection right after the first file.
  Duration ftpChunkDelay = Duration.zero;
  int? ftpAbortAfterBytes;

  /// How a cut-short file ends: true = the Wi-Fi link is lost (it goes silent, then both
  /// connections die; the receiver must notice by its own timeout); false = the camera closes only the data
  /// connection cleanly, which plain FTP cannot tell from a finished file.
  bool ftpAbortLosesLink = true;

  /// How long a lost link stays silent before the camera drops its sockets.
  Duration ftpStall = const Duration(seconds: 30);
  bool ftpDropControlAfterFirst = false;

  /// Wi-Fi pairing as the camera's description announces it: the initiator
  /// must be known. Unknown initiators are refused until [pairingOpen].
  bool requirePairing = false;
  bool pairingOpen = true;
}

import 'model/params.dart';

/// Per-photo lifecycle (requirements 3.1).
enum PhotoStatus {
  /// Still being received (progress 0..1). Not openable, not selectable.
  arriving,

  /// Waiting for the develop queue (shows the in-camera preview, "预览").
  pending,
  developing,
  done,

  /// Transfer interrupted ("传输中断" + retry).
  interrupted,

  /// Develop failed locally; shown like interrupted with a retry.
  failed,
}

/// Composite kinds of the "昨天" group (requirements 4.2.4).
/// Why developing failed, by what the user can do about it.
enum FailKind { gone, unsupported, unreadable, corrupt, other }

enum FailAction { retry, remove, none }

enum PhotoKind { photo, hdr, pano, live, video, bracket, frame, focus, burst, focusBracket }

/// A photo known to the app (MediaStore, system picker, a future FTP source, or the demo set).
/// Version of the engine's automatic correction (computeAutoAdjust). 2: Lightroom-style Auto (exposure, tone, vibrance on every photo).
const int kAutoVersion = 2;

class Photo {
  Photo({
    required this.id,
    required this.name,
    required this.addedMs,
    this.uri,
    this.path,
    this.camera,
    this.status = PhotoStatus.pending,
    this.previewPath,
    this.edit = EditState.empty,
    this.correction,
    this.correctionV,
    this.error,
    this.exported = false,
    this.favourite = false,
    this.aiCacheKeys = const {},
    this.progress = 0,
    this.flag = false,
    this.ratio,
    this.pxW,
    this.pxH,
    this.exif,
    this.demo,
    this.place,
    this.kind = PhotoKind.photo,
    this.badge,
    this.nearest,
    this.takenMs,
    this.pairedJpeg,
    this.pairedJpegUri,
    this.ftpExport,
    this.ftpExportError,
    this.ftpExportMs,
    this.liveSrc,
    this.liveStartMs,
    this.liveCoverMs,
    this.liveMute = false,
    this.liveGen = 0,
    this.liveSource = 0,
    this.liveInfo,
    this.mergeSources = const [],
    this.mergeReport,
  });

  final String id;
  final String name;
  final int addedMs;
  final List<String> mergeSources;
  final Map<String, dynamic>? mergeReport;
  bool get isMerged => kind == PhotoKind.hdr || kind == PhotoKind.pano || kind == PhotoKind.focus;

  /// content:// URI (MediaStore) when the file is not directly readable.
  String? uri;

  /// Real file path (imported copy, or MediaStore DATA path when readable).
  String? path;
  String? camera;
  PhotoStatus status;
  String? previewPath;
  EditState edit;

  /// Result of dapple_session_auto_json()["correction"] (legacy EditParams keys).
  Map<String, dynamic>? correction;

  /// Version of the automatic-correction algorithm that made [correction] ([kAutoVersion]); a stale or missing one is recomputed when the photo is next developed or opened.
  int? correctionV;
  String? error;
  bool exported;
  bool favourite;
  Set<String> aiCacheKeys;

  /// 0..1 while [PhotoStatus.arriving].
  double progress;

  /// Engine "建议检查" flag (amber dot).
  bool flag;

  /// width / height; null until known.
  double? ratio;

  /// Original pixel size (long side is the sensor / file resolution); null until probed.
  int? pxW, pxH;
  String? exif;

  void readExposureMetadata(Map<String, dynamic> info) {
    double value(String key) => (info[key] as num?)?.toDouble() ?? 0;
    String number(double x) => x == x.roundToDouble() ? x.toInt().toString() : x.toStringAsFixed(1);
    final iso = value('iso'), shutter = value('shutter'), aperture = value('aperture'), focal = value('focalLength');
    final denominator = shutter > 0 && shutter < 1 ? (1 / shutter).round() : 0;
    final reciprocal = denominator > 1 && (shutter * denominator - 1).abs() < .015;
    final fields = [
      if (iso > 0) 'ISO ${number(iso)}',
      if (shutter > 0) reciprocal ? '1/$denominator s' : '${number(shutter)} s',
      if (aperture > 0) 'ƒ/${number(aperture)}',
      if (focal > 0) '${number(focal)} mm',
    ];
    if (fields.isNotEmpty) exif = fields.join('  ·  ');
  }

  /// Index into `demoPhotos` (tests / screenshots only).
  int? demo;

  /// Location label for the group title, e.g. 外滩.
  String? place;
  PhotoKind kind;

  /// Corner badge text for composite-group items (EV, 1/4, HDR ...).
  String? badge;

  /// Nearest tone class from the engine ("mid-long"), cached.
  String? nearest;

  /// Capture time (EXIF) in ms since epoch; null until the file was probed.
  int? takenMs;

  /// RAW+JPEG pair: the camera JPEG that arrived with this RAW (kept, never listed on its own).
  String? pairedJpeg;
  String? pairedJpegUri;
  String? ftpExport, ftpExportError;
  int? ftpExportMs;

  /// Motion Photo (kind == live) provenance, so it can be regenerated: source video (MediaStore URI, or a path),
  /// clip start / cover time in ms, mute flag, and the generator revision that wrote the still and clip
  /// ([liveGenCurrent]). 0 = written before this was recorded (the false-colour 4:2:2 era).
  String? liveSrc;
  int? liveStartMs, liveCoverMs;
  bool liveMute;
  int liveGen;

  /// 源色彩 used (LiveSource index) and what the clip encode recorded (codec, profile, bit depth, audio, decoder).
  int liveSource;
  String? liveInfo;
  static const int liveGenCurrent = 2;

  /// Capture time when known, else the time it reached the phone.
  int get sortMs => takenMs ?? addedMs;

  bool get isRaw {
    final n = name.toLowerCase();
    return n.endsWith('.arw') || n.endsWith('.raf') || n.endsWith('.dng');
  }

  bool get openable => status != PhotoStatus.arriving && status != PhotoStatus.interrupted && status != PhotoStatus.failed;
  /// Why a photo could not be developed, in plain words: what happened, no guessed cause (guidelines 13.1). The raw [error] stays in
  /// the log.
  String get failReason => switch (failKind) {
        FailKind.gone => '原图不在了',
        FailKind.unsupported => '还不支持这种格式',
        FailKind.unreadable => '读不到原图',
        FailKind.corrupt => '文件已损坏',
        FailKind.other => '没处理成功',
      };

  FailKind get failKind {
    final e = (error ?? '').toLowerCase();
    if (e.contains('notfound') || e.contains('找不到') || e.contains('no such file') || e.contains('not found')) return FailKind.gone;
    if (e.contains('convert') || e.contains('cannot decode') || e.contains('unsupported')) return FailKind.unsupported;
    if (e.contains('cannot write')) return FailKind.other; // the engine could not write the preview: local, not the network
    if (e.contains('network') || e.contains('icloud') || e.contains('write')) return FailKind.unreadable;
    if (e.contains('decode') || e.contains('corrupt') || e.contains('truncated')) return FailKind.corrupt;
    return FailKind.other;
  }

  /// The one next step that can help (audit F06): reading again can work; a missing or broken original can only be removed; a format
  /// the engine does not read has no step (the tile says so).
  FailAction get failAction => switch (failKind) {
        FailKind.unreadable || FailKind.other => FailAction.retry,
        FailKind.gone || FailKind.corrupt => FailAction.remove,
        FailKind.unsupported => FailAction.none,
      };

  /// A develop failure (as opposed to a camera transfer that broke).
  bool get developFailed => status == PhotoStatus.failed && error != null;

  bool get processing => status == PhotoStatus.pending || status == PhotoStatus.developing;

  /// Chinese display title (file name without extension).
  String get title {
    final i = name.lastIndexOf('.');
    return i > 0 ? name.substring(0, i) : name;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'addedMs': addedMs,
        'uri': uri,
        'path': path,
        'camera': camera,
        'status': status.name,
        'previewPath': previewPath,
        'edit': edit.toJson(),
        'correction': correction,
        'correctionV': correctionV,
        'error': error,
        'exported': exported,
        'favourite': favourite,
        if (aiCacheKeys.isNotEmpty) 'aiCacheKeys': aiCacheKeys.toList(),
        'flag': flag,
        'ratio': ratio,
        'pxW': pxW,
        'pxH': pxH,
        'exif': exif,
        'nearest': nearest,
        'takenMs': takenMs,
        'pairedJpeg': pairedJpeg,
        if (pairedJpegUri != null) 'pairedJpegUri': pairedJpegUri,
        if (ftpExport != null) ...{'ftpExport': ftpExport, 'ftpExportError': ftpExportError, 'ftpExportMs': ftpExportMs},
        if (kind == PhotoKind.live) ...{'liveSrc': liveSrc, 'liveStartMs': liveStartMs, 'liveCoverMs': liveCoverMs, 'liveMute': liveMute, 'liveGen': liveGen, 'liveSource': liveSource, 'liveInfo': liveInfo},
        if (kind != PhotoKind.photo || isMerged) ...{'kind': kind.name, 'badge': badge},
        if (mergeSources.isNotEmpty) 'mergeSources': mergeSources,
        if (mergeReport != null) 'mergeReport': mergeReport,
      };

  factory Photo.fromJson(Map<String, dynamic> j, {bool legacyAuto = true}) => Photo(
        id: j['id'] as String,
        name: j['name'] as String,
        addedMs: (j['addedMs'] as num).toInt(),
        uri: j['uri'] as String?,
        path: j['path'] as String?,
        camera: j['camera'] as String?,
        status: PhotoStatus.values.firstWhere((s) => s.name == j['status'], orElse: () => PhotoStatus.pending),
        previewPath: j['previewPath'] as String?,
        edit: j['edit'] is Map ? EditState.fromJson((j['edit'] as Map).cast<String, dynamic>(), legacyAuto: legacyAuto) : EditState.empty.copyWith(auto: legacyAuto),
        correction: (j['correction'] as Map?)?.cast<String, dynamic>(),
        correctionV: (j['correctionV'] as num?)?.toInt(),
        error: j['error'] as String?,
        exported: (j['exported'] as bool?) ?? false,
        favourite: j['favourite'] == true,
        aiCacheKeys: (j['aiCacheKeys'] as List? ?? []).whereType<String>().toSet(),
        flag: (j['flag'] as bool?) ?? false,
        ratio: (j['ratio'] as num?)?.toDouble(),
        pxW: (j['pxW'] as num?)?.toInt(),
        pxH: (j['pxH'] as num?)?.toInt(),
        exif: j['exif'] as String?,
        nearest: j['nearest'] as String?,
        takenMs: (j['takenMs'] as num?)?.toInt(),
        pairedJpeg: j['pairedJpeg'] as String?,
        pairedJpegUri: j['pairedJpegUri'] as String?,
        ftpExport: j['ftpExport'] == 'saving' ? 'queued' : j['ftpExport'] as String?,
        ftpExportError: j['ftpExportError'] as String?,
        ftpExportMs: j['ftpExportMs'] as int?,
        liveSrc: j['liveSrc'] as String?,
        liveStartMs: (j['liveStartMs'] as num?)?.toInt(),
        liveCoverMs: (j['liveCoverMs'] as num?)?.toInt(),
        liveMute: (j['liveMute'] as bool?) ?? false,
        liveGen: (j['liveGen'] as num?)?.toInt() ?? 0,
        liveSource: (j['liveSource'] as num?)?.toInt() ?? 0,
        liveInfo: j['liveInfo'] as String?,
        mergeSources: (j['mergeSources'] as List?)?.cast<String>() ?? const [],
        mergeReport: (j['mergeReport'] as Map?)?.cast<String, dynamic>(),
        kind: PhotoKind.values.firstWhere((k) => k.name == j['kind'], orElse: () => PhotoKind.photo),
        badge: j['badge'] as String?,
      );
}

/// Global settings (requirements 4.13).
class AppSettings {
  AppSettings({
    this.defaultLookId = 'std',
    this.defaultBaseId,
    this.toneStrength = 60,
    this.autoProcess = false,
    this.exportLongEdge = 0,
    this.stripLocation = true,
    this.jpegQuality = 95,
    this.watchGallery = true,
    this.onboarded = false,
    this.ftpEnabled = false,
    this.ftpUser = 'dapple',
    this.ftpPass = '',
    this.ftpPort = 2121,
    this.ftpAutoExport = false,
    this.ftpRawOnly = true,
    this.ftpStyle,
    this.handedness = 0,
    this.haptics = true,
    this.handSide = 1,
    this.editorLayout = '',
  });
  String defaultLookId;

  /// Rendering base (film stock id or a modern id) new photos start with; null = the standard rendering.
  String? defaultBaseId;

  /// 0..100, default 60.
  double toneStrength;
  bool autoProcess;
  /// Long side in px for save / share; 0 = the photo's original size.
  int exportLongEdge;
  bool stripLocation;
  int jpegQuality;
  bool watchGallery;
  bool onboarded;

  /// Camera FTP receiver (Settings > 相机无线接收).
  bool ftpEnabled;
  String ftpUser;
  String ftpPass;
  int ftpPort;
  bool ftpAutoExport, ftpRawOnly;
  String? ftpStyle;

  /// Editor handedness (requirements 4.15.12): 0 auto, 1 left, 2 right.
  int handedness;

  /// Landmark haptics in the editor (4.15.9).
  bool haptics;

  /// Last resolved dominant side (0 left, 1 right), kept across sessions.
  int handSide;

  /// Serialized floating window memory (WindowManager.toJsonString).
  String editorLayout;
}

/// Camera connection card (requirements 4.2.2).
enum ConnState { connected, interrupted, disconnected, idle }

/// The parts of the FTP control protocol the three receiver backends share
/// (macOS [CameraFtpServer], iOS [LocalFtpBackend] and the foreground server).
/// Pure functions only: sockets, files and event emission stay in each backend
/// (transport); how a command line, a passive reply or a path argument is
/// understood is decided here, once.
library;

/// One control-channel line split into its verb (upper case) and argument.
class FtpCommand {
  const FtpCommand(this.verb, this.arg);
  final String verb, arg;

  /// Splits at the first space. [trimArg] drops spaces after the verb.
  factory FtpCommand.parse(String line, {bool trimArg = false}) {
    final space = line.indexOf(' ');
    final verb = (space < 0 ? line : line.substring(0, space)).toUpperCase();
    final arg = space < 0 ? '' : line.substring(space + 1);
    return FtpCommand(verb, trimArg ? arg.trimLeft() : arg);
  }
}

/// The reply to PASV ([extended] false) or EPSV ([extended] true) for a data
/// listener on [port]; [address] is the control connection's own address.
String ftpPassiveReply({
  required bool extended,
  required String address,
  required int port,
}) => extended
    ? '229 Entering Extended Passive Mode (|||$port|)'
    : '227 Entering Passive Mode (${address.replaceAll('.', ',')},${port ~/ 256},${port % 256})';

/// Resolves a path [arg] against [cwd] (both '/'-separated, [cwd] absolute)
/// into its segments below the root. '.' and empty segments vanish, '..' stops
/// at the root. Throws [FormatException] for control characters, backslashes
/// and hidden (dot-prefixed) names: a camera never needs them and they are
/// where partial uploads and traversal tricks live.
List<String> ftpPathSegments(String cwd, String arg) {
  if (RegExp(r'[\x00-\x1f\\]').hasMatch(arg)) throw const FormatException('bad path');
  final parts = <String>[];
  for (final part in (arg.startsWith('/') ? arg : '$cwd/$arg').split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (parts.isNotEmpty) parts.removeLast();
      continue;
    }
    if (part.startsWith('.')) throw const FormatException('hidden name');
    parts.add(part);
  }
  return parts;
}

/// '/'-joined [segments] as the virtual path a client sees.
String ftpVirtualPath(List<String> segments) => '/${segments.join('/')}';

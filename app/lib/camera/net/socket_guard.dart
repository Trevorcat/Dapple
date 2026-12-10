import 'dart:async';
import 'dart:io';

import 'trace.dart';

/// Makes a peer reset on [socket] a recorded, ordinary end instead of an
/// uncaught zone error.
///
/// A TCP peer that already closed answers our next write with RST. Linux (so
/// Android) reports that as `Connection reset by peer` / `Broken pipe`, and
/// `dart:io` delivers it on the socket's [Socket.done] future. When nothing
/// listens to that future it becomes an unhandled async error, whatever the
/// code that wrote to the socket did with its own write. Windows mostly
/// reports a clean close instead, which is why this only showed on Linux.
///
/// Every socket the app owns (accepted, connected, FTP data, PTP command and
/// event) goes through here once. Readers still see the same error on the
/// stream, so the typed failure paths are unchanged. Returns [socket].
S guardSocket<S extends Socket>(S socket, [String where = 'socket']) {
  socket.done.then<void>(
    (_) {},
    onError: (Object e, StackTrace st) => traceSwallowed('$where#done', e, st),
  );
  return socket;
}

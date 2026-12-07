import 'dart:async';
import 'dart:io';

enum FtpIssue {
  interrupted('传输中断，等相机续传'),
  login('相机登录失败：用户名或密码不对'),
  port('端口被占用，换一个端口'),
  connection('无法启动接收，请检查网络和端口'),
  inbox('无法访问接收文件夹，请重新选择'),
  space('磁盘空间不足，请腾出空间'),
  receive('接收失败，请从相机重试'),
  destination('无法写入导出文件夹，请重新选择'),
  exportPhoto('导出失败，请检查原片后重试');

  const FtpIssue(this.message);
  final String message;

  static FtpIssue start(Object error) {
    if (error is SocketException) {
      final code = error.osError?.errorCode;
      // Dart handles duplicate listeners in one VM before the OS can return EADDRINUSE.
      final alreadyBound = const {48, 98, 10048}.contains(code) || (error.osError?.message.contains('binding multiple times') ?? false);
      return alreadyBound ? port : connection;
    }
    return error is FormatException ? login : inbox;
  }

  static FtpIssue upload(Object error) {
    if (error is SocketException || error is TimeoutException) return interrupted;
    if (error is FileSystemException) return error.osError?.errorCode == 28 ? space : inbox;
    return receive;
  }

  /// Older libraries can contain a native exception in the export job field.
  static String display(String? stored, {required FtpIssue fallback}) =>
      values.where((issue) => issue.message == stored).firstOrNull?.message ?? fallback.message;

  void log(Object detail, {String? file}) => stderr.writeln('dapple ftp [$name]${file == null ? "" : " $file"}: $detail');
}

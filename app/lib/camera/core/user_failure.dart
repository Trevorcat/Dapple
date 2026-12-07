/// A failure that already carries a message safe to show to the user. A
/// driver's own errors implement this so the session can surface them without
/// knowing the brand.
abstract interface class UserFacingFailure {
  String get userMessage;
}

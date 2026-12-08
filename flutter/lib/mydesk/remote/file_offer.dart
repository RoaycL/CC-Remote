import 'dart:async';

/// Files the controlled side offered to this controller: (FFI of the
/// session, JSON {"files": [{path, name, dir, size}]}). The remote window
/// of that session pulls them (remote_drop.dart).
final mdFileOffers = StreamController<(Object?, String)>.broadcast();

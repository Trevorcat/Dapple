import 'dart:ffi' as ffi;

import 'dapple_bindings.dart';
import 'merge_atomics.g.dart';

/// The five atomic operations must come from the same library as the merge worker.
/// Missing symbols disable native merging; they must never enable plain-memory fallback.
class MergeAtomics {
  static const symbols = {
    'dapple_progress_cell_fraction',
    'dapple_progress_cell_stage',
    'dapple_progress_cell_set_fraction',
    'dapple_cancel_flag_load',
    'dapple_cancel_flag_store',
  };

  static MergeAtomicBindings? fromLibrary(ffi.DynamicLibrary library) {
    if (!symbols.every(library.providesSymbol)) return null;
    return MergeAtomicBindings(library);
  }

  static final MergeAtomicBindings? instance = _open();

  static MergeAtomicBindings? _open() {
    try {
      return fromLibrary(DappleBindings.openLibrary());
    } catch (_) {
      return null;
    }
  }
}

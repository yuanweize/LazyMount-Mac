import Darwin
import LazyMountMac

// The parent treats a nonzero exit as a structured unavailable result.
// Raw tool output and paths stay inside the helper.
do { try await IOWorkerEntry.run() }
catch { exit(1) }

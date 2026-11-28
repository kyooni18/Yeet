/// The usage text `yeet memory` prints for no arguments, `help` or `--help`. It mirrors `HELP` in `src/cli/memory.rs`.
enum MemoryHelp {
    static let text = #"""
    Native memory management (JSON output; current workspace):
      yeet memory list [QUERY]
      yeet memory search QUERY
      yeet memory get ID
      yeet memory save FILE|- [--local-only]
      yeet memory edit ID REVISION FILE|-
      yeet memory delete ID REVISION --confirm
      yeet memory privacy ID REVISION local-only
      yeet memory privacy ID REVISION shared --confirm-declassification
      yeet memory settings [FILE|-]
      yeet memory profiles
      yeet memory reconcile
      yeet memory probe-cloud PROFILE_ID PROVIDER/MODEL --allow-cloud
      yeet memory local catalog
      yeet memory local status MODEL
      yeet memory local install MODEL --download
      yeet memory local remove MODEL --confirm
      yeet memory local validate MODEL PROFILE_ID
      yeet memory local index MODEL PROFILE_ID
      yeet memory local recall MODEL PROFILE_ID QUERY

    Text is stored locally; '-' reads stdin. Revision arguments prevent stale edits.
    Local-only content is not exposed to models in this initial backend checkpoint.
    Cloud probing sends only a bundled fixture, never your memories.
    Managed inference is CPU-native and offline after installation.
    Enabled shared memories support agent tools, automatic lexical recall and post-commit session capture.
    Reconcile retries eligible committed runs; it never backfills pre-enable history.
    The local TUI manager opens via /memories or Settings → Manage memories.
    Protected agent context and automatic semantic workers remain gated.
    """#
}

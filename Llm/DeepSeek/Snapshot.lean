import Llm.Snapshot

/-!
# `Llm.DeepSeek.Snapshot`

The payload-free facts observed from one DeepSeek response stream. The snapshot type itself is
the provider-neutral `Llm.Snapshot.ObserveSnapshot`; this module preserves the `Llm.DeepSeek.ObserveSnapshot`
name for the observer and the attempt lifecycle.
-/

namespace Llm.DeepSeek

/-- Read-only facts of an observed DeepSeek stream, with no payload, message or raw bytes. -/
abbrev ObserveSnapshot := Llm.Snapshot.ObserveSnapshot

end Llm.DeepSeek

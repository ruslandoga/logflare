# Replay policy

Run `mix run --no-start examples/architecture/replay-policy/test.exs` at the repository root. The examples use the checkout’s transforms and encoder with in-memory events. They send no traffic.

A source can remove named metadata paths before copying fields. The encoder adds a marker for raw or already formatted messages. Replay must quarantine a record when neither the marker nor the operator can establish its format. A copy to a rule target goes to its system sink first. Each attached destination gets its own result, so failure at one attachment does not block another.

This adds an experimental field to a version 3 record. Keep these bytes separate from live queues. Production readers must understand the marker before writers emit it. Older records need an explicit interpretation based on where they came from. Removing a source path does not remove earlier aliases or copies already on disk. Replaying a partially delivered batch can duplicate successful writes.

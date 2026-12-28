# Retry a partially mirrored release

From the repository root, run the example with Elixir. All registry responses
are simulated. The code has no credentials or network access.

```sh
elixir examples/architecture/mirror-retry/check.exs
```

The versioned Docker workflow names two destinations in a single command.
This example shows how to report and retry each destination independently.

1. Resolve the Docker Hub version tag once to a manifest digest. Save the
   digest, source reference and both target tags from `Mirror.pin/2` in the
   release record before the first copy.
2. Pass that same record to `Mirror.attempt/3` on every attempt. Its inspection
   callback returns `{:ok, digest}`, `:missing` or `{:error, reason}`. A matching
   destination needs no copy. A failed inspection leaves the tag untouched.
3. For a missing or mismatched tag, copy from the recorded digest. The copy
   callback returns `:ok` or `{:error, reason}`. Inspect the target again after a
   successful copy. Keep each result and require both mirrors to verify.

In production, compare the same manifest index on every registry. A platform
manifest may have a different digest. Handle timeouts and authentication
errors explicitly in each callback. Protect release tags from concurrent
writers and decide whether overwriting a mismatched tag should require
approval. A registry that rewrites manifests may never produce a matching
digest.

The example assumes trusted release tags and in-memory state. It cannot
prove that the source is authentic, persist a release record, check actual
registry permissions or recover an overwritten tag.

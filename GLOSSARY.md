# Jit

The language Jit uses for what it knows about an open repository and how it notices that something changed.

## Language

**Status**:
What Git reports about a repository as a whole: its current branch, how many files changed, and the operation in progress.
_Avoid_: Snapshot, tick, refresh result

**Changed files**:
The files Git lists as different from the last commit, each with its **File stamp**.
_Avoid_: Entries, status list

**File stamp**:
Cheap evidence of which version of a file was seen, taken without reading the file's content. Equal stamps mean its diff and line counts are the same; different stamps mean they may not be.
_Avoid_: Fingerprint (the stronger check, which reads the content before a change is written), hash, revision

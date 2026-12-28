# Changelog

## 0.6.2 - 2026-12-28

- Write only the files that differ in `Repository#checkout`, which switches branches about 10 times as fast in a repository of 3,000 files and leaves the other files' modification times alone
- Keep local edits, staged or not, in files that both branches share, and name the files that would be overwritten otherwise
- Record checkouts in the reflog, so that `git checkout -` and `@{-1}` work afterwards
- Check out branches in repositories with submodules unless a submodule changes
- Stop hiding an edit from `git status` when a file is changed without changing its size in the second in which it was staged, and Thuban then writes the index

## 0.6.1 - 2026-12-24

- Add `Repository#rev_parse` for short object IDs, `~`, `^`, `@{number}`, `@{upstream}`, and `revision:path` expressions
- Add `Repository#changes` to list the files that differ between two revisions
- Add `Repository#log`, which lists the same commits as `git log` in the same order and can be limited to a file or directory
- Add `Repository#tags`, `#create_tag` for lightweight and annotated tags, and `#delete_tag`
- Add `Repository#stash_apply` and `#stash_drop`
- Stop cherry-pick, revert, reset, pull, and stash from overwriting local edits hidden by assume-unchanged or skip-worktree, and from clearing those flags
- Write only the files that change in those operations instead of rewriting the whole worktree
- Add `Repository#config` and read includes, line continuations, and environment overrides as Git does
- Read objects from alternates and keep working when Git repacks an open repository
- Read shallow clones up to their boundary instead of failing on the missing parents
- Match Git's status for nested repositories, submodules that are not checked out, intent-to-add, assume-unchanged, and skip-worktree entries, and stop hiding files listed in `.ignore`
- Match Git's ignore rules for bracket expressions, `core.ignoreCase`, and patterns that are not UTF-8
- Read paths, commit messages, and identities that are not ASCII, and honor the commit encoding header
- Replace colliding files and directories when staging, and keep nested repositories out of stashes
- Reject branch names that collide with packed branches, and remove the empty directories of deleted branches
- Reject reftable repositories, which were misread
- Push repositories that contain submodules
- Speed up blame, merge-base, tree writing, status, and staging, and push only objects the remote lacks

## 0.6.0 - 2026-09-17

- Add transactional repository-level merge conflict resolution with stale-state checks and Git-compatible type status.

## 0.5.0 - 2026-09-17

- Expose parsed commit signatures and separate author and committer identities in `commit!`
- Add current author and committer identity lookup with `Repository#signature`
- Add bounded commit history traversal with `Repository#each_commit`
- Add cancellable high-level fetch and push controls and fast-forward-only pull
- Honor `core.filemode` when reporting worktree changes

## 0.4.1 - 2026-09-17

- Load remote transport providers only when remote operations are used

## 0.4.0 - 2026-09-15

- Add pkt-line parsing and smart HTTP protocol v2/v0 reference discovery
- Add smart HTTP fetch negotiation and bounded pack ingestion
- Add configured repository remotes and remote-tracking ref updates
- Add redacted Basic, Bearer, callback, and Git credential-helper authentication
- Add bounded SSH ref discovery and fetch through the system SSH client
- Add local, smart HTTP, and SSH push with refspecs, leases, atomic updates, and progress
- Add fetch progress, shallow depth negotiation, and `blob:none` partial fetches

## 0.3.0 - 2026-09-15

- Add loose object, tree, and commit writing
- Add index mutation with v2/v3/v4 encoding and raw optional-extension preservation
- Add locked loose and packed ref updates with reflogs and optimistic old-OID checks
- Add index-to-tree commit creation and amend support
- Add merge-base, reset, and three-way cherry-pick and revert operations
- Add Git-compatible stash push, list, and three-way pop operations
- Add delta-free PACK v2 writing with progress and checksum reporting

## 0.2.0 - 2026-09-14

- Add `Thuban::IgnoreMatcher.load` with Git-compatible ignore source precedence
- Publish the ignore matcher API and type signatures

## 0.1.0 - 2026-09-12

- Initial release

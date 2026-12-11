# Aerion: on-disk layout and mail introspection (removed)

**Removed 2026-12-05.** Aerion was dropped from the system and its local data
(`~/.local/share/aerion`, `~/.cache/aerion`, `~/.config/aerion`) deleted. This
page is kept as a record of the on-disk layout; nothing here is live.

Aerion (`hkdb/aerion`, Wails + Svelte IMAP/SMTP client) was installed from
nixpkgs with `withOAuth = true` — see [packages](../packages.md#system-packages).
Everything it knows about your mail lives in one plaintext SQLite file, which
makes it usable as a data source for local tooling (summaries, triage,
search) — and means the mail is only as protected as the filesystem.

Version described: 0.3.6 (source tag `v0.3.6`, same code the package builds).

## Paths

XDG paths, all created `0700`, files `0600`:

| Path | Contents |
| --- | --- |
| `~/.local/share/aerion/aerion.db` | **everything mail-related**: accounts, folders, messages + bodies, drafts, contacts, keys, settings |
| `~/.local/share/aerion/aerion.db-wal`, `-shm` | WAL (on) — recent writes live here until checkpoint, which runs every 5 min |
| `~/.local/share/aerion/device.key` | 64 B: 32 B salt + 32 B AES-256 key. Only used for the `encrypted_*` columns' fallback path |
| `~/.local/share/aerion/attachments/<msgid[0:8]>/<filename>` | attachments, but only ones you saved/opened (`_1`, `_2` suffixes on collision) |
| `~/.local/share/aerion/extensions/<name>/data.db` | per-extension SQLite (Calendar/Contacts; both **ship disabled**, so the dir stays empty until you opt in — see below) |
| `~/.local/share/aerion/{keys,search}/` | PGP keyring dir, search index dir — **both created but unused** by 0.3.6 |
| `~/.local/share/aerion/{hsts-storage.sqlite,storage/,mediakeys/}` | WebKit webview leftovers (HSTS state, localStorage, DRM keys) |
| `~/.config/aerion/`, `~/.config/aerion/accounts/` | created, effectively empty (config lives in the DB) |
| `~/.cache/aerion/{bodies,avatars,WebKitCache,CacheStorage}` | `bodies/` unused; avatars and the webview caches are real |
| `/tmp/aerion-<uid>/{instance,ipc}.sock` | single-instance lock + Wails IPC. Internal transport, not a stable API — don't script against it |

Delete account/mail state completely with
`rm -rf ~/.local/share/aerion ~/.cache/aerion ~/.config/aerion`.

## Database

36 tables. The ones worth knowing:

| Table | Notes |
| --- | --- |
| `accounts` | per-account IMAP/SMTP config, `sync_period_days` (default 30), `sync_interval` (min, default 30), `sync_all_folders`, `*_folder_path` special-use mapping, sign/encrypt policies. Passwords/tokens are `encrypted_password`, `encrypted_smtp_password`, `encrypted_access_token`, `encrypted_refresh_token` |
| `folders` | `folder_type` ∈ `inbox, sent, drafts, trash, spam, archive, all, starred, folder`; `uid_validity`/`uid_next`/`highest_mod_seq` for IMAP state, `total_count`/`unread_count` |
| `messages` | the payload — see below |
| `attachments` | metadata for all attachments (`filename`, `content_type`, `size`, `content_id`, `is_inline`, `local_path`). `content` BLOB holds bytes **only for inline** parts (keeps the DB small); everything else is fetched from IMAP on demand |
| `drafts` | composer state including `body_html`/`body_text`, `attachments_data`, and PGP/S-MIME encrypted variants |
| `identities` | from-name/address + signature (`signature_html`/`signature_text`, plaintext) |
| `messages_fts` | FTS5 over subject/from/to/cc/snippet/`body_text`, `content='messages'` — external-content, so no second verbatim copy of the text, but the inverted index does hold the terms |
| `settings`, `app_state` | generic key/value (`settings` ≈ UI prefs, `app_state` ≈ sync bookkeeping) |
| `oauth_tokens`, `pgp_keys`, `smime_certificates`, `extension_secrets`, `trusted_certificates` | credentials material; private-key/secret columns are `encrypted_*` and go through the OS keyring first, AES-256-GCM (`device.key`) as fallback |

### `messages` columns that matter

```
id            UUID (primary key)          thread_id       conversation grouping
account_id    -> accounts.id              in_reply_to     Message-ID
folder_id     -> folders.id               references_list JSON array of Message-IDs
uid           IMAP UID (UNIQUE per folder with folder_id)
message_id    Message-ID                  date            header Date (text, Go time layout)
subject, from_name, from_email,
to_list, cc_list, bcc_list                <- JSON arrays of address objects, not RFC strings
snippet       first 200 chars of the body
is_read, is_starred, is_answered, is_forwarded, is_draft, is_deleted
size, has_attachments
body_text, body_html                      the mail itself, plaintext
body_fetched  1 = body download attempted  body_failed  1 = parse+fetch failed, excluded from retries
pgp_encrypted / smime_encrypted + pgp_raw_body / smime_raw_body
received_at   row insert time
```

Bodies are fetched **after** the header sync, in the background, for every
message inside `sync_period_days` (30 by default). Rows older than the window
are deleted by `DeleteOlderThan`. So `body_text IS NULL` legitimately means
"encrypted", "parse failed", "not yet fetched", or "pruned".

### Extensions are opt-in

Calendar and Contacts are first-party extensions that ship disabled: every
bridge call returns `calendar: extension disabled` / `contacts: extension
disabled` until toggled on in Settings → Extensions. The flag is a settings row
(`extension_<id>_enabled = true`, `internal/settings/store.go:195`), i.e. it
lives in `aerion.db`, not in a config file — and nothing about it depends on
the desktop having a calendar stack (no EDS, no GNOME Online Accounts).

Toggling only unlocks the UI; sources come after, in the extension's own
settings: CalDAV with Basic auth, Google/Microsoft via incremental OAuth
consent. Extension state goes to `extensions/<name>/data.db`. The Google and
Microsoft calendar slots resolve to the unverified "Aerion - Google (Testing)"
client, so expect an unverified-app warning and ~7-day re-consent cycles.

## What is and isn't encrypted

- Mail, subjects, snippets, drafts, signatures, folder names: **plaintext**.
  Protection is file permissions (`0600`) only — no SQLCipher, no passphrase,
  and there is no UI setting for local encryption. This is why the machine is
  not a place to assume confidentiality: see
  [ideas/disk-encryption.md](../../ideas/disk-encryption.md) for what full-disk
  encryption would and would not fix.
- Credentials: OS keyring primary (`org.freedesktop.secrets`, provided here by
  Plasma's `ksecretd`), AES-256-GCM with `device.key` as fallback. The key
  file sits next to the DB, so treat that fallback as obfuscation.
- PGP/S-MIME messages store only the raw ciphertext (`*_raw_body`); decryption
  happens at view time and the plaintext is never written back. A tool reading
  the DB therefore sees nothing for encrypted mail — it must not attempt to
  decrypt.
- No `VACUUM`, no `PRAGMA secure_delete`: deleted rows/accounts survive in free
  pages and in the WAL until overwritten. If removable-media hygiene ever
  matters, `VACUUM` after deleting an account.

## Reading it for local summarization

Rules: open **read-only**, never write to `aerion.db` (the app owns the schema
and will migrate it under you), and store derived data in your own database
keyed by `messages.id`.

```bash
sqlite3 "file:$HOME/.local/share/aerion/aerion.db?mode=ro" \
  "PRAGMA busy_timeout=5000; SELECT count(*) FROM messages;"
```

python3 with the stdlib `sqlite3` module is enough (`file:...?mode=ro` URI,
`uri=True`); nothing needs to be installed. Useful queries:

```sql
-- newest inbox mail with usable text (last 7 days)
SELECT m.date, m.from_email, m.subject, length(m.body_text), m.body_text
FROM messages m JOIN folders f ON f.id = m.folder_id
WHERE f.folder_type = 'inbox' AND m.is_deleted = 0
  AND m.body_text IS NOT NULL AND m.body_text <> ''
  AND m.date >= datetime('now', '-7 days')
ORDER BY m.date DESC;

-- one thread, oldest first
SELECT date, from_email, body_text FROM messages
WHERE thread_id = ? ORDER BY date;

-- full-text search (external-content FTS5, so MATCH works)
SELECT m.id, m.subject, snippet(messages_fts, 6, '[', ']', '…', 12)
FROM messages_fts JOIN messages m ON m.rowid = messages_fts.rowid
WHERE messages_fts MATCH 'invoice OR rechnung' LIMIT 20;

-- attachments of one message
SELECT filename, content_type, size, is_inline FROM attachments WHERE message_id = ?;
```

Practical notes:

- `to_list`/`cc_list` are JSON text → parse, don't split on commas.
- `date` is text in one of Go's layouts; sort/filter with
  `datetime(date)` after eyeballing one row, or order by `received_at`.
- A WAL reader from the same user works while the app runs; concurrent writes
  (the app syncing) can still produce `SQLITE_BUSY` → set `busy_timeout`.
- For a "what's new" pass, filter on `is_read`, `is_starred`, `date`, and
  `body_failed = 0`.
- Bodies are ~200 chars in `snippet`; use `body_text` for real summaries, and
  fall back to tag-stripped `body_html` when `body_text` is empty.

### Local model endpoints

Summarization wants the chat model; the services have **no autostart**
([radiance](../radiance.md), [embeddings](../embeddings.md), [lfm-vl](../lfm-vl.md)):

| Service | Port | Endpoint | Use |
| --- | --- | --- | --- |
| `radiance-qwen4` | 8092 | `/v1/chat/completions` | default summarizer (`ai on -l`) |
| `llama-embed` | 8088 | `/v1/embeddings` | dedupe/cluster, thread-level semantic search (`ai on -e`) |
| `llama-vl` | 8090 | `/v1/chat/completions` | scanned/image attachments (`ai on lfm`) |

(The `llama-inkling`/`llama-inkling-unbound` services that used to sit here
were removed 2026-12-11; see [inkling](inkling.md).)

Only one LLM at a time fits in VRAM (~10 GiB each). A 256k context means a
whole thread or a day of mail fits in one prompt, so per-mail calls are not
needed — prefer one call per thread/batch, with the mail text quoted and
`body_html` stripped.

A tool in this repo would live in `scripts/` (with a `home/` module if it
needs to be on PATH) and keep its state in e.g.
`~/.local/state/aerion-summary/index.db` — `messages.id` (UUID) plus a content
hash is the natural idempotency key, since Aerion rewrites `body_text` when it
re-fetches a body.

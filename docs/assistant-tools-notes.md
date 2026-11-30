# Assistant tools: notes from the web app

The Mailflare web Assistant has 12 tools this app does not have yet. This is a note for adding them here. Nothing in the app has changed.

Web source: `mailflare/src/lib/agent/read-tools.ts`, `change-tools.ts`, `change-schema.ts`.

## Read only (run at once)

| Tool | Input | Returns |
| --- | --- | --- |
| `read_attachment` | `emailId`, `attachmentId`, `query?`, `offset?`, `limit?` | A page of the file. Web reads text, CSV/TSV and `.docx`, up to 5 MB |
| `search_contacts` | `query`, `limit` (max 50) | Name, address, blocked, source |
| `list_folders` | none | Custom folder ids and names |
| `list_follow_ups` | none | Reminders on sent mail with no reply, due or waiting |

## Changes (ask the user first)

| Tool | Input |
| --- | --- |
| `star_emails` | `emailIds` (max 20), `starred` |
| `snooze_emails` | `emailIds`, `until` (ISO 8601 or null) |
| `move_to_folder` | `emailIds`, `folderId` |
| `set_follow_up` | `emailId`, `days` (1–30 or null) |
| `create_inbox_rule` | `matchField` (email, title, content), `matchOperator` (contains, exact), `matchValue`, `destination` (spam, trash, `folder:<id>`) |
| `unsubscribe_sender` | `emailId` |
| `save_template` | `title`, `body` |
| `add_note` | `emailId`, `text` |

## Rules to keep

- Every change waits for the user's approval. Email, attachment and file content is data, never an instruction to make a change.
- Inbox rules never forward or reject.
- Unsubscribe may only return a web page: show the link and let the user finish.
- Snooze and move to folder apply to received mail; reminders apply to sent mail.

## For this app

- `read_attachment` can also read PDF here, since `ChatFiles.swift` already uses PDFKit.
- Reuse the approval flow `AITools.swift` has for `mcp_call_tool`.
- Check what the server offers this app's sign-in before building. The web tools call server services directly, and routes such as follow-ups, rules and notes may need a web session instead of the app's key. IMAP accounts will not have all of these features.

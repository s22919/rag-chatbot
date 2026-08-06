# Design note: restricting library uploads to text formats

- **Date:** 2026-08-06
- **Relates to:** [FR-10](traceability-matrix.md#fr-10--enforcing-text-only-formats-at-the-point-of-upload) (chat-upload check, already documented) — this note adds a second, independent layer at the SharePoint library itself, and defines the concrete allow-list both layers now share via `ia-config.yaml`'s `file_type_policy`.
- **Implements:** `docs/information-architecture/ia-config.yaml`'s `file_type_policy`, `provisioning/modules/KbProvisioning.psm1`'s `Test-KbFileExtensionAllowed`/`Get-KbFileSignatureMatch`/`Test-KbFileConformant`/`Get-KbLibraryFileTypeFindings`/`Move-KbFileToQuarantine`, `provisioning/scripts/14-verify-library-file-types.ps1`.

## What "text format" concretely means here

A format only qualifies if the **entire byte stream** is human-readable text in a known encoding — no binary container, no embedded-object capability, nothing that requires an application to parse a structure before you can read the content.

**Allowed (`file_type_policy.allowed_extensions`): `.txt`, `.md`, `.csv`.** That's the full list, deliberately short.

**Explicitly excluded, and why — this is the part worth being precise about:**

| Format | Why it's excluded, despite sometimes being called "text" |
|---|---|
| `.docx` / `.xlsx` / `.pptx` (and legacy `.doc` / `.xls` / `.ppt`) | **See "Does .docx count?" below — the direct answer to your question.** |
| `.rtf` | Genuinely ASCII/text-encoded at the character level, but the format's `\object` control word can carry an embedded OLE object encoded as hex inside the text stream — a binary payload smuggled through a format that reads as "plain text" to a naive check. Historically a real exploit vector for exactly this reason. Excluded despite being closer to the line than `.docx`. |
| `.pdf` | Binary container: can embed fonts, images, and JavaScript actions. Not a judgment call. |
| `.html` / `.htm` | Human-readable and technically plain text, but capable of embedding `<script>` and pulling in external resources. Excluded by default for this use case (knowledge-base articles have no need for it); revisit only if there's an actual requirement for rendered HTML content. |
| `.json` / `.xml` / `.yaml` | Genuinely plain text, and could reasonably be added later if a requirement for structured documents shows up. Left out for now because nothing in this project's requirements calls for structured-data uploads, and every addition to the allow-list is a decision that should trace to a real need, not a "why not." |

## Does `.docx` count? No — and the reason is mechanical, not stylistic

A `.docx` file is a **ZIP archive** (magic bytes `50 4B 03 04`, i.e. `PK..`) containing a directory of XML parts, media files, and relationship metadata. That it's "XML-based" describes what's *inside* the zip, not what the file *is* when it lands in a library — the file-as-delivered is a binary compound container, structurally identical in kind to any other `.zip`. Concretely, that container can carry:

- **Embedded OLE objects** — another document, a spreadsheet, or an executable payload embedded as an object inside the Word document.
- **Media parts** — images, embedded fonts, arbitrary binary blobs under `word/media/`.
- **External relationship references** — `.docx`'s `_rels` XML can point at an external URL (the basis of "remote template injection," where opening the document triggers a request to an attacker-controlled server).

None of that is inspectable by treating the file as text, and none of it is something a "this is basically XML" argument makes safe. The same reasoning applies to `.xlsx` and `.pptx` (same OOXML/ZIP structure) and, for a different mechanical reason, to legacy `.doc`/`.xls`/`.ppt` (OLE compound binary format, capable of carrying macros). All are excluded.

## Why this needs a SECOND, independent layer at the library

FR-10's existing mitigation (traceability matrix, already documented) covers the **Teams chat-upload path only**: an Attachment-question check in Copilot Studio Topic logic, backed by a Power Automate content-sniffing step. That's real coverage, but it's scoped to one entry point. Files can land in a lifecycle library through other paths that never touch that Topic logic at all:

- A scope `administrator` (Full Control on all 4 libraries — CLAUDE.md rule 15) uploading directly through the SharePoint web UI or OneDrive sync.
- A PnP/Graph script or a different Power Automate flow writing to the library.
- Any future integration this project hasn't built yet.

A restriction that only lives in the chat flow doesn't cover any of those. This note's mitigation is the library-side complement, not a replacement for FR-10's chat-side check — the two together are meant to be closer to "covered everywhere," not "covered twice in the same place."

## What SharePoint Online actually offers natively (researched, not assumed)

There is **no native, per-library, admin-configurable allow-list gate** for uploads in SharePoint Online:

- The only extension-based control SharePoint Online enforces on its own is a **fixed, non-configurable, tenant-wide blocklist** of a small set of dangerous types (`.exe`, `.dll`, and similar) — you cannot extend, shrink, or re-scope this list, and it doesn't get you to "text-only."
- `Set-SPOTenantSyncClientRestriction -ExcludedFileExtensions` looks like a candidate but isn't: it only restricts the **OneDrive sync client**. A browser upload, a Teams file share, or an API/PnP call is completely unaffected by it.
- Both native mechanisms check the file's **extension only**, never its actual content — trivially defeated by a rename, which is exactly why this design adds magic-byte sniffing on top (see below).

Given that, there is no way to implement a true preventive gate using only SharePoint Online admin settings. The two realistic building blocks are a **Power Automate flow** reacting to file creation, or a **scheduled script** that sweeps and reconciles — both are reactive, not preventive, by construction.

## What was implemented

**A detective (not preventive) reconciliation sweep**, `provisioning/scripts/14-verify-library-file-types.ps1`, run against every lifecycle library in every scope:

1. **Extension check** — the file's name against `file_type_policy.allowed_extensions`.
2. **Magic-byte check** — the file's leading bytes against `file_type_policy.magic_byte_denylist` (ZIP/OOXML, Windows executable, PDF, legacy OLE compound, RTF), specifically to catch a binary file renamed to `.txt` — the extension check alone cannot.

Both checks are driven from the same `ia-config.yaml` section FR-10's chat-upload mitigation should also read from, so "what counts as text" has exactly one definition project-wide (CLAUDE.md rule 7).

**Default mode is report-only.** Passing `-Quarantine` additionally *moves* (never deletes) each non-conforming file into a `_Rejected` subfolder within the same library — reversible, and leaves a visible trail for a human to act on. This mirrors the existing posture in `11-assign-library-permissions.ps1`: a finding gets surfaced, not silently auto-remediated, because a false positive on an automatic *delete* is a much worse failure mode than a false positive on a flag.

A script implemented this way instead of a Power Automate flow is a deliberate choice, not a default: this repo already made the same call for the archive-retention mechanism ([ADR 0002](../adr/0002-archive-deletion-mechanism.md)) — a flow can be disabled by the same `administrator` group whose access it's partly meant to bound, so running the sweep on a schedule under a service-principal/CI identity the scope administrators don't control preserves separation of duties the same way. Whatever schedules `14` in this environment (CI cron, Azure Automation, etc.) should use a service principal, not a scope admin's own credentials.

## What this does NOT cover — read this before treating the requirement as satisfied

- **It's reactive, not preventive.** A non-conforming file is live in the library for the window between its upload and the next scheduled run of `14`. There is no SharePoint Online mechanism available today that closes this window to zero.
- **Content risk is out of scope.** Extension and magic-byte checks constrain the *container format*, not the *content*. A file that is legitimately, entirely plain text can still contain anything — a prompt-injection payload, sensitive data that shouldn't be there, or simply wrong information. This control has nothing to say about any of that; it only stops binary containers from posing as text.
- **The magic-byte list is a denylist, not a whitelist.** A `$null` (no match) result means "not a recognized binary container we checked for," not "confirmed well-formed plain text." A sufficiently unusual binary format not in the denylist would pass the sniff. Extend `magic_byte_denylist` in `ia-config.yaml` if a new container format needs catching — it's a config change, not a code change.
- **Only the first 16 bytes are inspected**, and the whole file is downloaded via `Get-PnPFile` to get them (PnP.PowerShell has no ranged/partial-download cmdlet). Fine for this project's expected document sizes; a real cost on a library with many large files. A future optimization, not a correctness gap.
- **Version history isn't addressed.** Quarantining the current version doesn't purge a non-conforming prior version still sitting in the file's version history.
- **Anyone with Full Control could remove or disable whatever runs this script**, same structural gap ADR 0002 already named for Power Automate flows — mitigated only as far as "run it under an identity the scope admins don't control," which is an operational discipline, not something this script enforces on its own.
- **This is this repo's least-verified PnP surface after the retention-label and permission-granting code.** `Get-PnPFile -AsMemoryStream`'s exact return behavior, `Get-PnPListItem`'s `FieldValues` shape, and `Move-PnPFile`'s parameter contract are all unconfirmed against a real tenant — see `Get-KbLibraryFileTypeFindings`'s and `Move-KbFileToQuarantine`'s docstrings in `KbProvisioning.psm1` before trusting `14` in production.

# Downright Feature Matrix

This matrix defines Downright’s product scope and how to verify it.

## Product scope

| Area | Commitment | Acceptance signal |
|---|---|---|
| Platform | macOS 14+, direct download, MIT source | App launches on supported macOS |
| Source safety | Exact text, byte-stable save and copy | Round-trip corpus stays byte-identical |
| Modes | Editable Document view and Source Focus share one TextKit 2 surface | Switching preserves selection and scroll position |
| Markdown | CommonMark and GFM | Parser and render corpus passes |
| Extensions | Math, front matter, callouts, wikilinks, paths, Mermaid | Extension tests pass, no false math in shell text |
| Code | Native syntax highlighting, diff fences, copy | Canonical language tests pass |
| Tables | Render, wrap, numeric alignment, edit in Live | Long cells remain readable and editable |
| Images | Native block/inline images, linked badge rows, caption, lightbox; opt-in remote loading and paused animation | Missing image has safe fallback; network consent is document-scoped |
| Navigation | Outline, heading jump, folding, structural zoom | Levels 1–5 preserve anchor position |
| Tasks | Grouped task panel and direct checkbox toggle | Toggle writes one source edit |
| Density gutter | Shape, changes, search, tasks, progress | Gutter state matches document ranges |
| Find | Text, regex, replace, hidden and folded text | Matches map to source ranges |
| External writes | Watch, rendered diff, unread marks, conflicts | Dirty buffer never gets clobbered |
| History | Local content-addressed snapshots and timeline | Restore is undoable and local |
| Paths | Resolve document and git-root paths; open editor | Existing and missing paths are distinct |
| Workspace | Optional folder tree, local index, search, links, and backlinks | One file works without workspace |
| Workflow | Tidy, move/promote/demote, split, compare, export | Commands preserve source invariants |
| Smart Paste | URL, HTML, TSV, code-safe plain text | One reversible source edit |
| Front matter | Visual fields with exact source fallback | Unknown fields and formatting survive |
| Asset Doctor | Find, relink, copy, rename, optimise, and inspect assets | Actions preview their source changes |
| Document Lens | Structure, health, links, assets, tasks, and changes | A selection maps to an exact source range |
| Document Health | Structure, access, references, links, media, syntax, prose | Stable findings and safe local fixes |
| Render Targets | Built-in and custom renderer profiles | Exact findings and reversible proposals |
| Review | Local comments, suggestions, and resolved state in sidecars | Markdown stays clean; stale anchors are visible |
| Reader profiles | Saved typography, finite 60–120 character or Full width measure, chrome, and motion sets | Profiles do not change source |
| Visual Debugger | Source range, AST block, style, target, and asset state | A render element explains its inputs |
| Command palette | Searchable actions, keys, scope, and recent use | Every action has one command owner |
| Trust | Per-file and per-folder link, asset, and automation trust | Untrusted content cannot cause an external effect |
| Quick Look | Preview and thumbnail extensions | Preview meets time and memory limits |
| Themes | JSON themes, warm light/dark, VS Code/Shiki import | Theme reload changes semantic tokens |
| Preferences | Appearance, typography, editor, keys, advanced | Settings round-trip and apply live |
| Accessibility | VoiceOver, keyboard, contrast, motion, transparency | Accessibility audit has no release blocker |
| CLI | `down` and `md` open files and stdin | Terminal launch opens the target document |
| System integration | Quick Look, unopened-file Spotlight metadata, macOS Services, in-app sharing, App Intents | Each entry operates on the intended document or command |
| AI | Optional on-device Apple Intelligence tools only | Core path works with AI absent or disabled |

## Explicitly out of scope

| Feature | Decision |
|---|---|
| Required vault or global content database | Excluded; files and optional folder workspaces are equal entry points |
| Cloud graph or social knowledge network | Excluded; local workspace links and backlinks are allowed |
| Sync, collaboration, multiplayer | Excluded |
| Plugin system or marketplace | Excluded |
| Code execution, shell, notebook evaluation | Excluded |
| Cloud AI or required account | Excluded for 1.0 |
| Windows, Linux, iOS, Mac App Store target | Excluded for 1.0 |
| Reverse editor integration | Deferred; one-way path opening is enough |

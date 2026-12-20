# [entWatch] Discord - Copilot Instructions

## Repository Overview

This repository contains **[entWatch] Discord** (`entWatch_discord.smx`), a SourceMod plugin that relays
[entWatch-4](https://github.com/srcdslab/sm-plugin-entwatch-4) item and admin activity to Discord webhooks
and to the server logs. It has no SQL storage.

Before 1.3.1 this repository held `EntWatch_Discord`, a ban/unban relay for the DZ EntWatch
(`srcdslab/sm-plugin-EntWatch`, archived) built on RelayHelper. That plugin and its API are gone.

### Key Components
- **Main Plugin**: `addons/sourcemod/scripting/entWatch_discord.sp`
- **Build, package and release**: `.github/workflows/ci.yml`

## Technical Environment

- **Language**: SourcePawn
- **Platform**: SourceMod 1.12+
- **Build**: `rumblefrog/setup-sp` + `spcomp` in GitHub Actions, for SM 1.12, 1.13.0.7427 and the newest
  snapshot (non blocking)
- **Target Game**: Counter-Strike: Source (entWatch-4)

## Dependencies

1. **entWatch-4** (`srcdslab/sm-plugin-entwatch-4`), required: `entWatch_core.inc` and its `classes/`
   (forwards and the `CItem`, `CItemButton`, `CItemTrigger`, `CConfig` methodmaps).
2. **DiscordWebhookAPI** (`srcdslab/sm-plugin-DiscordWebhookAPI`): `#tryinclude <discordWebhookAPI>`.
   Without it at compile time, every Discord part is compiled out (`_discordWebhookAPI_included_`) and the
   plugin only writes the server logs.
3. **Extended-Discord** (`srcdslab/sm-plugin-Extended-Discord`), optional at run time: avatar links and
   error logging, used only when the `ExtendedDiscord` library is loaded.

The CI clones all three with `git clone --depth=1` and copies their includes into
`addons/sourcemod/scripting/include/`.

## Events Relayed

| entWatch-4 forward | Feed |
| --- | --- |
| `EW_OnClientItemWeaponInteract`, `EW_OnClientItemButtonInteract`, `EW_OnClientItemTriggerInteract` | Item |
| `EW_OnAdminTransferItem`, `EW_OnAdminSpawnItem` | Admin |
| `EW_OnRestrictBroadcast`, `EW_OnUnrestrictBroadcast`, `EW_OnOfflineRestrictBroadcast` | Admin |

Item and Admin activity each have their own webhook and thread, and can be turned on or off separately for
Discord and for the server logs.

## Discord Queue

Outgoing messages go through one queue per feed: at most one request in flight per webhook, lines batched
into one code block message, sends spaced out to stay under Discord's per-webhook rate limit (shared when two
feeds use the same webhook), and failures back off honouring `Retry-After` instead of being resent at once.
Keep these properties when changing the sending code: a single 429 used to turn into a storm.

## Configuration

`AutoExecConfig(true, "entWatch_Discord")` creates `cfg/sourcemod/entWatch_Discord.cfg`. ConVars:

- `entwatch_discord_item_server`, `entwatch_discord_admin_server`: write the feed to the server logs.
- `entwatch_discord_authid`: SteamID format in the lines (0 engine, 1 Steam2, 2 Steam3, 3 SteamID64).
- `entwatch_discord_item_enable`, `entwatch_discord_admin_enable`: send the feed to Discord.
- `entwatch_discord_item_webhook`, `entwatch_discord_admin_webhook` (`FCVAR_PROTECTED`): webhook URLs.
- `entwatch_discord_item_threadid`, `entwatch_discord_admin_threadid` (`FCVAR_PROTECTED`): optional thread.
- `entwatch_discord_retry`, `entwatch_discord_rate`, `entwatch_discord_queue_max`, `entwatch_discord_batch`:
  queue tuning.
- `entwatch_discord_username`, `entwatch_discord_avatar`: webhook identity. Discord rejects usernames that
  contain "discord" or "clyde".

## Code Style

- `#pragma semicolon 1` and `#pragma newdecls required`; new-style declarations and methodmaps.
- Globals prefixed `g_` with a type letter (`g_hCvar_Item_Webhook`, `g_bItem_Discord`, `g_sItem_URL`).
- Tabs for indentation.
- No warnings: the CI builds treat them as failures.

## Building Locally

```bash
# From addons/sourcemod/scripting, with the three dependencies' includes copied into include/:
spcomp -i include -o ../plugins/entWatch_discord.smx entWatch_discord.sp
```

## Versioning

Every change bumps `version` in `myinfo` (MAJOR.MINOR.PATCH). A push to the default branch replaces the
`latest` release; a tag creates a versioned release.

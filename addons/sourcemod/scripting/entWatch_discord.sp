//====================================================================================================
//
// Name: [entWatch] Discord
// Author: .Rushaway, inspired by "EntWatch Logs Manager" (DarkerZ[RUS], .Rushaway)
// Description: Relays entWatch-4 item/admin activity to Discord webhooks.
//              No SQL: Discord + server logs only. Item and Admin activity keep
//              their own webhook (and thread) configuration.
//
//              Outgoing messages go through a per-webhook queue: at most one request
//              is in flight at a time, lines are batched into a single message and
//              sends are spaced out so we stay under Discord's webhook rate limit.
//              Failures back off (honouring Retry-After) instead of being resent
//              immediately, which is what used to turn a single 429 into a storm.
//
//====================================================================================================
// Recommended Sourcemod Version: 1.12.0.7225 or above
//====================================================================================================
#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <entWatch_core>

// Using discordWebhookAPI: https://github.com/srcdslab/sm-plugin-DiscordWebhookAPI
#tryinclude <discordWebhookAPI>

#undef REQUIRE_PLUGIN
#tryinclude <ExtendedDiscord> // https://github.com/srcdslab/sm-plugin-Extended-Discord
#define REQUIRE_PLUGIN

#define WEBHOOK_ITEM   1
#define WEBHOOK_ADMIN  2

#if defined _discordWebhookAPI_included_
#define QUEUE_COUNT        3     // index 0 unused, WEBHOOK_ITEM / WEBHOOK_ADMIN
#define QUEUE_LINE_MAX     512
#define QUEUE_PUMP_RATE    0.5   // how often we look at the queues
#define QUEUE_STUCK_AFTER  30.0  // a request in flight longer than this is considered lost
#define QUEUE_WARN_EVERY   60.0  // minimum delay between two "queue is overflowing" warnings
#define QUEUE_BACKOFF_MAX  120.0 // never back off longer than this

#define CODEBLOCK_PREFIX   "```txt\n"
#define CODEBLOCK_SUFFIX   "\n```"
#endif

ConVar
	g_hCvar_Item_Server,
	g_hCvar_Admin_Server,
	g_hCvar_AuthID;

AuthIdType g_AuthType = AuthId_Steam2;

#if defined _discordWebhookAPI_included_
ConVar
	g_hCvar_Item_Discord,
	g_hCvar_Admin_Discord,
	g_hCvar_Item_Webhook,
	g_hCvar_Admin_Webhook,
	g_hCvar_Webhook_Retry,
	g_hCvar_Webhook_Rate,
	g_hCvar_Queue_Max,
	g_hCvar_Batch,
	g_hCvar_Username,
	g_hCvar_Avatar,
	g_hCvar_Item_ThreadID,
	g_hCvar_Admin_ThreadID;
#endif

bool
	g_bItem_Server  = true,
	g_bAdmin_Server = true;

#if defined _discordWebhookAPI_included_
bool
	g_bItem_Discord  = false,
	g_bAdmin_Discord = false,
	g_bExtDiscord    = false;

int   g_iRetry     = 3;
int   g_iQueueMax  = 200;
float g_fRate      = 1.0;
bool  g_bBatch     = true;

char
	g_sItem_URL[WEBHOOK_URL_MAX_SIZE],
	g_sAdmin_URL[WEBHOOK_URL_MAX_SIZE],
	g_sUsername[128],
	g_sAvatar[256],
	g_sItem_ThreadID[32],
	g_sAdmin_ThreadID[32];

// One queued log line. Map/date are stored per line so a batch never mislabels
// entries that were produced before a map change.
enum struct QueuedLine
{
	char sMap[128];
	char sDate[24];
	char sTime[16];
	char sBody[QUEUE_LINE_MAX];
}

enum struct WebhookQueue
{
	ArrayList hLines;
	bool      bBusy;        // a request is currently in flight
	float     fSentAt;      // when that request was started (watchdog)
	float     fNextSend;    // earliest time we are allowed to send again
	int       iRetries;     // retries already spent on sInFlight
	int       iDropped;     // lines dropped since the last warning
	float     fLastWarn;
	char      sInFlight[WEBHOOK_MSG_MAX_SIZE];
	char      sInFlightURL[WEBHOOK_URL_MAX_SIZE];
}

WebhookQueue g_Queues[QUEUE_COUNT];

// Discord rate limits per WEBHOOK, not per thread. Item and Admin activity are
// routinely two threads of the same webhook, which means one shared budget:
// this maps a webhook URL to the earliest time anyone may post to it again.
StringMap g_hRateGates;

// Which queue gets first refusal on the next free slot, rotated every tick so a
// busy item feed cannot starve admin activity out of the shared budget.
int g_iPumpCursor;
#endif

char g_sCurrentMap[128];
char g_sSteamIDs[MAXPLAYERS + 1][EW_MAX_STEAMID_LENGTH];

public Plugin myinfo =
{
	name        = "[entWatch] Discord",
	author      = ".Rushaway",
	description = "Relays entWatch-4 item and admin activity to Discord webhooks.",
	version     = "1.3.1",
	url         = "https://github.com/srcdslab/sm-plugin-EntWatch-Discord"
};

public void OnPluginStart()
{
	g_hCvar_Item_Server  = CreateConVar("entwatch_discord_item_server",  "1", "Whether item activity is written to the server logs.");
	g_hCvar_Admin_Server = CreateConVar("entwatch_discord_admin_server", "1", "Whether admin activity is written to the server logs.");
	g_hCvar_AuthID       = CreateConVar("entwatch_discord_authid", "1", "AuthID format for logged SteamIDs: 0 = Engine, 1 = Steam2 (STEAM_1:...), 2 = Steam3 ([U:1:...]), 3 = SteamID64.", _, true, 0.0, true, 3.0);

#if defined _discordWebhookAPI_included_
	g_hCvar_Item_Discord   = CreateConVar("entwatch_discord_item_enable",  "0", "Whether item activity is sent to Discord.");
	g_hCvar_Admin_Discord  = CreateConVar("entwatch_discord_admin_enable", "0", "Whether admin activity is sent to Discord.");

	g_hCvar_Item_Webhook   = CreateConVar("entwatch_discord_item_webhook",  "", "Items activity webhook URL of your Discord channel.", FCVAR_PROTECTED);
	g_hCvar_Admin_Webhook  = CreateConVar("entwatch_discord_admin_webhook", "", "Admin activity webhook URL of your Discord channel.", FCVAR_PROTECTED);

	g_hCvar_Webhook_Retry  = CreateConVar("entwatch_discord_retry", "3", "Number of retries if a webhook fails. Retries are delayed and honour Discord's Retry-After.", _, true, 0.0, true, 10.0);
	g_hCvar_Webhook_Rate   = CreateConVar("entwatch_discord_rate", "1.0", "Minimum delay in seconds between two requests to the same webhook. Discord allows 5 requests per 2 seconds; do not go below 0.5.", _, true, 0.5, true, 30.0);
	g_hCvar_Queue_Max      = CreateConVar("entwatch_discord_queue_max", "200", "Maximum number of log lines kept waiting per webhook. Oldest lines are dropped past this.", _, true, 10.0, true, 5000.0);
	g_hCvar_Batch          = CreateConVar("entwatch_discord_batch", "1", "Pack several log lines into a single Discord message. Strongly recommended on busy servers.");

	g_hCvar_Username       = CreateConVar("entwatch_discord_username", "entWatch", "Discord username. Note: Discord rejects webhook usernames containing \"discord\" or \"clyde\" (HTTP 400).");
	g_hCvar_Avatar         = CreateConVar("entwatch_discord_avatar", "https://avatars.githubusercontent.com/u/110772618?s=200&v=4", "URL to the avatar image.");

	/* Thread config */
	g_hCvar_Item_ThreadID  = CreateConVar("entwatch_discord_item_threadid",  "0", "Items activity: if a thread_id is provided, the message is sent in that thread.", FCVAR_PROTECTED);
	g_hCvar_Admin_ThreadID = CreateConVar("entwatch_discord_admin_threadid", "0", "Admin activity: if a thread_id is provided, the message is sent in that thread.", FCVAR_PROTECTED);
#endif

	g_bItem_Server  = g_hCvar_Item_Server.BoolValue;
	g_bAdmin_Server = g_hCvar_Admin_Server.BoolValue;
	g_AuthType      = view_as<AuthIdType>(g_hCvar_AuthID.IntValue);

	HookConVarChange(g_hCvar_Item_Server,  Cvar_Changed);
	HookConVarChange(g_hCvar_Admin_Server, Cvar_Changed);
	HookConVarChange(g_hCvar_AuthID,       Cvar_Changed);

#if defined _discordWebhookAPI_included_
	g_bItem_Discord  = g_hCvar_Item_Discord.BoolValue;
	g_bAdmin_Discord = g_hCvar_Admin_Discord.BoolValue;
	g_iRetry         = g_hCvar_Webhook_Retry.IntValue;
	g_fRate          = g_hCvar_Webhook_Rate.FloatValue;
	g_iQueueMax      = g_hCvar_Queue_Max.IntValue;
	g_bBatch         = g_hCvar_Batch.BoolValue;

	g_hCvar_Item_Webhook.GetString(g_sItem_URL, sizeof(g_sItem_URL));
	g_hCvar_Admin_Webhook.GetString(g_sAdmin_URL, sizeof(g_sAdmin_URL));
	g_hCvar_Username.GetString(g_sUsername, sizeof(g_sUsername));
	g_hCvar_Avatar.GetString(g_sAvatar, sizeof(g_sAvatar));
	g_hCvar_Item_ThreadID.GetString(g_sItem_ThreadID, sizeof(g_sItem_ThreadID));
	g_hCvar_Admin_ThreadID.GetString(g_sAdmin_ThreadID, sizeof(g_sAdmin_ThreadID));

	HookConVarChange(g_hCvar_Item_Discord,  Cvar_Changed);
	HookConVarChange(g_hCvar_Admin_Discord, Cvar_Changed);
	HookConVarChange(g_hCvar_Item_Webhook,  Cvar_Changed);
	HookConVarChange(g_hCvar_Admin_Webhook, Cvar_Changed);
	HookConVarChange(g_hCvar_Webhook_Retry, Cvar_Changed);
	HookConVarChange(g_hCvar_Webhook_Rate,  Cvar_Changed);
	HookConVarChange(g_hCvar_Queue_Max,     Cvar_Changed);
	HookConVarChange(g_hCvar_Batch,         Cvar_Changed);
	HookConVarChange(g_hCvar_Username,      Cvar_Changed);
	HookConVarChange(g_hCvar_Avatar,        Cvar_Changed);
	HookConVarChange(g_hCvar_Item_ThreadID,  Cvar_Changed);
	HookConVarChange(g_hCvar_Admin_ThreadID, Cvar_Changed);

	for (int i = 1; i < QUEUE_COUNT; i++)
		g_Queues[i].hLines = new ArrayList(sizeof(QueuedLine));

	g_hRateGates = new StringMap();

	CreateTimer(QUEUE_PUMP_RATE, Timer_PumpQueues, _, TIMER_REPEAT);
#endif

	AutoExecConfig(true, "entWatch_Discord");

	GetCurrentMap(g_sCurrentMap, sizeof(g_sCurrentMap));

	for (int i = 1; i <= MaxClients; i++)
		if (IsClientInGame(i) && !IsFakeClient(i))
			OnClientPostAdminCheck(i);
}

public void OnAllPluginsLoaded()
{
#if defined _discordWebhookAPI_included_
	g_bExtDiscord = LibraryExists("ExtendedDiscord");
#endif
}

public void OnLibraryAdded(const char[] sName)
{
#if defined _discordWebhookAPI_included_
	if (strcmp(sName, "ExtendedDiscord", false) == 0)
		g_bExtDiscord = true;
#endif
}

public void OnLibraryRemoved(const char[] sName)
{
#if defined _discordWebhookAPI_included_
	if (strcmp(sName, "ExtendedDiscord", false) == 0)
		g_bExtDiscord = false;
#endif
}

public void OnMapStart()
{
	GetCurrentMap(g_sCurrentMap, sizeof(g_sCurrentMap));
}

public void OnClientPostAdminCheck(int iClient)
{
	if (IsFakeClient(iClient))
		return;

	GetClientAuthId(iClient, g_AuthType, g_sSteamIDs[iClient], sizeof(g_sSteamIDs[]), false);

	// Strip the surrounding brackets from Steam3 ids so "[U:1:123]" reads as "U:1:123"
	// once we wrap it in our own "(%s)".
	if (g_AuthType == AuthId_Steam3)
	{
		ReplaceString(g_sSteamIDs[iClient], sizeof(g_sSteamIDs[]), "[", "");
		ReplaceString(g_sSteamIDs[iClient], sizeof(g_sSteamIDs[]), "]", "");
	}
}

public void OnClientDisconnect_Post(int iClient)
{
	// Cleared post-disconnect: entWatch-4 fires EW_WEAPON_INTERACTION_DISCONNECT from
	// its own OnClientDisconnect, and we still want the SteamID for that line.
	g_sSteamIDs[iClient][0] = '\0';
}

public void Cvar_Changed(ConVar convar, const char[] oldValue, const char[] newValue)
{
	if (convar == g_hCvar_Item_Server)
		g_bItem_Server = convar.BoolValue;
	else if (convar == g_hCvar_Admin_Server)
		g_bAdmin_Server = convar.BoolValue;
	else if (convar == g_hCvar_AuthID)
	{
		g_AuthType = view_as<AuthIdType>(StringToInt(newValue));
		for (int i = 1; i <= MaxClients; i++)
			if (IsClientInGame(i) && !IsFakeClient(i))
				OnClientPostAdminCheck(i);
	}
#if defined _discordWebhookAPI_included_
	else if (convar == g_hCvar_Item_Discord)
		g_bItem_Discord = convar.BoolValue;
	else if (convar == g_hCvar_Admin_Discord)
		g_bAdmin_Discord = convar.BoolValue;
	else if (convar == g_hCvar_Item_Webhook)
		convar.GetString(g_sItem_URL, sizeof(g_sItem_URL));
	else if (convar == g_hCvar_Admin_Webhook)
		convar.GetString(g_sAdmin_URL, sizeof(g_sAdmin_URL));
	else if (convar == g_hCvar_Webhook_Retry)
		g_iRetry = convar.IntValue;
	else if (convar == g_hCvar_Webhook_Rate)
		g_fRate = convar.FloatValue;
	else if (convar == g_hCvar_Queue_Max)
		g_iQueueMax = convar.IntValue;
	else if (convar == g_hCvar_Batch)
		g_bBatch = convar.BoolValue;
	else if (convar == g_hCvar_Username)
		convar.GetString(g_sUsername, sizeof(g_sUsername));
	else if (convar == g_hCvar_Avatar)
		convar.GetString(g_sAvatar, sizeof(g_sAvatar));
	else if (convar == g_hCvar_Item_ThreadID)
		convar.GetString(g_sItem_ThreadID, sizeof(g_sItem_ThreadID));
	else if (convar == g_hCvar_Admin_ThreadID)
		convar.GetString(g_sAdmin_ThreadID, sizeof(g_sAdmin_ThreadID));
#endif
}

//====================================================================================================
// Handlers
//====================================================================================================
static void Item_Handler(int iClient, const char[] sAction, const char[] sItemName)
{
	bool bDiscord = false;
#if defined _discordWebhookAPI_included_
	bDiscord = (g_bItem_Discord && g_sItem_URL[0] != '\0');
#endif

	if (!g_bItem_Server && !bDiscord)
		return;

	// iClient can be invalid here: math_counter outputs forward the map entity's
	// activator, which is often worldspawn or an out-of-range entity index.
	char sActor[128];
	FormatActor(iClient, sActor, sizeof(sActor), "The map");

	char sBody[QUEUE_LINE_MAX];
	FormatEx(sBody, sizeof(sBody), "%s %s %s", sActor, sAction, sItemName);

	if (g_bItem_Server)
	{
		int iLogClient = IsValidActor(iClient) ? iClient : 0;
		LogAction(iLogClient, -1, "[EW-Discord] %s - %s", g_sCurrentMap, sBody);
	}

#if defined _discordWebhookAPI_included_
	if (bDiscord)
		Queue_Push(WEBHOOK_ITEM, sBody);
#endif
}

static void Admin_Handler(const char[] sBody)
{
	bool bDiscord = false;
#if defined _discordWebhookAPI_included_
	bDiscord = (g_bAdmin_Discord && g_sAdmin_URL[0] != '\0');
#endif

	if (!g_bAdmin_Server && !bDiscord)
		return;

	if (g_bAdmin_Server)
		LogMessage("[EW-Discord] %s - %s", g_sCurrentMap, sBody);

#if defined _discordWebhookAPI_included_
	if (bDiscord)
		Queue_Push(WEBHOOK_ADMIN, sBody);
#endif
}

static bool IsValidActor(int iClient)
{
	return (iClient >= 1 && iClient <= MaxClients && IsClientInGame(iClient));
}

static void FormatActor(int iClient, char[] sBuffer, int iLength, const char[] sFallback)
{
	if (IsValidActor(iClient))
		FormatEx(sBuffer, iLength, "%N (%s)", iClient, g_sSteamIDs[iClient]);
	else
		strcopy(sBuffer, iLength, sFallback);
}

static void GetItemName(CItem hItem, char[] sBuffer, int iLength)
{
	sBuffer[0] = '\0';
	if (hItem == null || hItem.hConfig == null)
		return;

	hItem.hConfig.GetName(sBuffer, iLength);
}

//====================================================================================================
// Forwards from entWatch-4 - Item activity
//====================================================================================================
public void EW_OnClientItemWeaponInteract(int iClient, CItem hItem, int iInteractionType)
{
	char sItemName[EW_MAX_NAME_LENGTH];
	GetItemName(hItem, sItemName, sizeof(sItemName));

	switch (iInteractionType)
	{
		case EW_WEAPON_INTERACTION_DROP:       Item_Handler(iClient, "has dropped item",        sItemName);
		case EW_WEAPON_INTERACTION_DEATH:      Item_Handler(iClient, "has died with item",      sItemName);
		case EW_WEAPON_INTERACTION_PICKUP:     Item_Handler(iClient, "has picked up item",      sItemName);
		case EW_WEAPON_INTERACTION_DISCONNECT: Item_Handler(iClient, "disconnected with item",  sItemName);
	}
}

public void EW_OnClientItemButtonInteract(int iClient, CItemButton hItemButton)
{
	char sItemName[EW_MAX_NAME_LENGTH];
	GetItemName(hItemButton.hItem, sItemName, sizeof(sItemName));

	// The button's configured "name" is the attack/ability label shown in the
	// in-game activation message - include it here when set.
	char sButtonName[32];
	if (hItemButton.hConfigButton != null)
		hItemButton.hConfigButton.GetName(sButtonName, sizeof(sButtonName));

	char sAction[64] = "activated the button of item";
	if (sButtonName[0] != '\0')
		FormatEx(sAction, sizeof(sAction), "activated '%s' of item", sButtonName);

	Item_Handler(iClient, sAction, sItemName);
}

public void EW_OnClientItemTriggerInteract(int iClient, CItemTrigger hItemTrigger)
{
	char sItemName[EW_MAX_NAME_LENGTH];
	GetItemName(hItemTrigger.hItem, sItemName, sizeof(sItemName));
	Item_Handler(iClient, "touched the trigger of item", sItemName);
}

//====================================================================================================
// Forwards from entWatch-4 - Admin activity
//====================================================================================================
public void EW_OnAdminTransferItem(int iAdmin, CItem hItem, int iSender, int iReceiver)
{
	char sItemName[EW_MAX_NAME_LENGTH];
	GetItemName(hItem, sItemName, sizeof(sItemName));

	char sActor[128], sSender[128], sReceiver[128];
	FormatActor(iAdmin,    sActor,    sizeof(sActor),    "SERVER");
	FormatActor(iSender,   sSender,   sizeof(sSender),   "the ground");
	FormatActor(iReceiver, sReceiver, sizeof(sReceiver), "nobody");

	char sBody[QUEUE_LINE_MAX];
	FormatEx(sBody, sizeof(sBody), "%s transfered %s from %s to %s", sActor, sItemName, sSender, sReceiver);

	Admin_Handler(sBody);
}

public void EW_OnAdminSpawnItem(int iAdmin, CConfig hConfig, const char[] sItemName, int iReceiver, bool bStripped)
{
	char sActor[128], sReceiver[128];
	FormatActor(iAdmin,    sActor,    sizeof(sActor),    "SERVER");
	FormatActor(iReceiver, sReceiver, sizeof(sReceiver), "nobody");

	char sBody[QUEUE_LINE_MAX];
	FormatEx(sBody, sizeof(sBody), "%s spawned %s on %s%s",
		sActor, sItemName, sReceiver, bStripped ? " (stripped)" : "");

	Admin_Handler(sBody);
}

public void EW_OnRestrictBroadcast(int iAdmin, int iClient, int iDuration, const char[] sReason, const char[] sAdminName, const char[] sAdminSteamID, const char[] sClientName, const char[] sClientSteamID)
{
	char sDuration[24];
	FormatDuration(iDuration, sDuration, sizeof(sDuration));

	char sBody[QUEUE_LINE_MAX];
	FormatEx(sBody, sizeof(sBody), "%s (%s) restricted %s (%s) %s. Reason: %s",
		sAdminName, sAdminSteamID, sClientName, sClientSteamID, sDuration, sReason);

	Admin_Handler(sBody);
}

public void EW_OnUnrestrictBroadcast(int iAdmin, int iClient, const char[] sReason, const char[] sAdminName, const char[] sAdminSteamID, const char[] sClientName, const char[] sClientSteamID)
{
	char sBody[QUEUE_LINE_MAX];
	FormatEx(sBody, sizeof(sBody), "%s (%s) unrestricted %s (%s). Reason: %s",
		sAdminName, sAdminSteamID, sClientName, sClientSteamID, sReason);

	Admin_Handler(sBody);
}

public void EW_OnOfflineRestrictBroadcast(int iAdmin, int iDuration, const char[] sReason, const char[] sAdminName, const char[] sAdminSteamID, const char[] sClientName, const char[] sClientSteamID)
{
	char sDuration[24];
	FormatDuration(iDuration, sDuration, sizeof(sDuration));

	char sBody[QUEUE_LINE_MAX];
	FormatEx(sBody, sizeof(sBody), "%s (%s) offline restricted %s (%s) %s. Reason: %s",
		sAdminName, sAdminSteamID, sClientName, sClientSteamID, sDuration, sReason);

	Admin_Handler(sBody);
}

static void FormatDuration(int iDuration, char[] sBuffer, int iLength)
{
	if (iDuration == -1)
		strcopy(sBuffer, iLength, "for this session");
	else if (iDuration == 0)
		strcopy(sBuffer, iLength, "permanently");
	else
		FormatEx(sBuffer, iLength, "for %d minutes", iDuration);
}

//====================================================================================================
// Discord webhook queue
//====================================================================================================
#if defined _discordWebhookAPI_included_

//----------------------------------------------------------------------------------------------------
// Purpose: Append a log line to a webhook's queue. Never sends directly - the pump timer
//          decides when we are allowed to talk to Discord.
//----------------------------------------------------------------------------------------------------
static void Queue_Push(int iType, const char[] sBody)
{
	if (g_Queues[iType].hLines == null)
		return;

	QueuedLine line;
	strcopy(line.sMap, sizeof(line.sMap), g_sCurrentMap);
	FormatTime(line.sDate, sizeof(line.sDate), "%Y-%m-%d", GetTime());
	FormatTime(line.sTime, sizeof(line.sTime), "%H:%M:%S", GetTime());
	strcopy(line.sBody, sizeof(line.sBody), sBody);

	// Everything ends up inside a Discord code block: neutralise anything that could
	// close it early and let a crafted player name inject markdown or a mass ping.
	SanitizeForCodeBlock(line.sBody, sizeof(line.sBody));

	g_Queues[iType].hLines.PushArray(line);

	// Bounded on purpose: if Discord stays unreachable for hours we must not grow
	// without limit. Oldest lines go first, recent activity is the useful one.
	int iOverflow = g_Queues[iType].hLines.Length - g_iQueueMax;
	if (iOverflow > 0)
	{
		for (int i = 0; i < iOverflow; i++)
			g_Queues[iType].hLines.Erase(0);

		g_Queues[iType].iDropped += iOverflow;
		Queue_WarnOverflow(iType);
	}

	// Only bypasses the timer for an otherwise idle relay: with a backlog in play
	// the tick decides, so neither feed monopolises the shared budget.
	if (!g_Queues[iType].bBusy && GetEngineTime() >= g_Queues[iType].fNextSend && Queue_NothingElsePending(iType))
		Queue_Pump(iType);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Rate-limited warning about a queue that keeps overflowing.
//----------------------------------------------------------------------------------------------------
static void Queue_WarnOverflow(int iType)
{
	float fNow = GetEngineTime();
	if (fNow - g_Queues[iType].fLastWarn < QUEUE_WARN_EVERY)
		return;

	g_Queues[iType].fLastWarn = fNow;
	Queue_LogError("[EW-Discord] %s queue is overflowing, %d line(s) dropped. Discord is rate limiting us or the webhook is misconfigured.",
		(iType == WEBHOOK_ITEM) ? "Item" : "Admin", g_Queues[iType].iDropped);
	g_Queues[iType].iDropped = 0;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Single place that reports webhook problems, so the retry path can never
//          spam the console (that console I/O is synchronous and stalls the game thread).
//----------------------------------------------------------------------------------------------------
static void Queue_LogError(const char[] sFormat, any ...)
{
	char sBuffer[512];
	VFormat(sBuffer, sizeof(sBuffer), sFormat, 2);

#if defined _extendeddiscord_included
	if (g_bExtDiscord)
	{
		ExtendedDiscord_LogError(sBuffer);
		return;
	}
#endif
	LogError(sBuffer);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Earliest time we may post to this webhook again, across every queue using it.
//----------------------------------------------------------------------------------------------------
static float RateGate_Get(const char[] sWebhookURL)
{
	float fTime;
	if (g_hRateGates == null || !g_hRateGates.GetValue(sWebhookURL, fTime))
		return 0.0;

	return fTime;
}

static void RateGate_Set(const char[] sWebhookURL, float fTime)
{
	if (g_hRateGates == null || sWebhookURL[0] == '\0')
		return;

	// Never bring a gate forward: a backoff set by one queue must hold for the other.
	float fCurrent;
	if (g_hRateGates.GetValue(sWebhookURL, fCurrent) && fCurrent > fTime)
		return;

	g_hRateGates.SetValue(sWebhookURL, fTime);
}

//----------------------------------------------------------------------------------------------------
// Purpose: True when no other queue is waiting to use the shared budget, so a single
//          event can go out immediately instead of waiting for the next tick.
//----------------------------------------------------------------------------------------------------
static bool Queue_NothingElsePending(int iType)
{
	for (int i = 1; i < QUEUE_COUNT; i++)
	{
		if (i == iType || g_Queues[i].hLines == null)
			continue;

		if (g_Queues[i].bBusy || g_Queues[i].hLines.Length > 0 || g_Queues[i].sInFlight[0] != '\0')
			return false;
	}

	return true;
}

public Action Timer_PumpQueues(Handle timer)
{
	int iCount = QUEUE_COUNT - 1;

	// The cursor is advanced by whoever actually sends, not once per tick: the
	// shared gate reopens on ticks of a single parity, so a per-tick rotation
	// would hand first refusal to the same queue every time.
	for (int i = 0; i < iCount; i++)
		Queue_Pump(1 + ((g_iPumpCursor + i) % iCount));

	return Plugin_Continue;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Send the next batch for a webhook if the rate limit allows it.
//----------------------------------------------------------------------------------------------------
static void Queue_Pump(int iType)
{
	if (g_Queues[iType].hLines == null)
		return;

	float fNow = GetEngineTime();

	// A callback that never fired would otherwise wedge this queue forever.
	if (g_Queues[iType].bBusy)
	{
		if (fNow - g_Queues[iType].fSentAt < QUEUE_STUCK_AFTER)
			return;

		Queue_LogError("[EW-Discord] %s webhook request timed out after %.0f seconds, unblocking the queue.",
			(iType == WEBHOOK_ITEM) ? "Item" : "Admin", QUEUE_STUCK_AFTER);

		g_Queues[iType].bBusy    = false;
		g_Queues[iType].iRetries = 0;
		g_Queues[iType].sInFlight[0] = '\0';
	}

	if (fNow < g_Queues[iType].fNextSend)
		return;

	if (g_Queues[iType].sInFlight[0] == '\0' && g_Queues[iType].hLines.Length <= 0)
		return;

	// Resolved before building a batch: a misconfigured webhook must not consume
	// queued lines that it is going to drop anyway.
	char sWebhookURL[WEBHOOK_URL_MAX_SIZE], sThreadID[32];
	if (!Queue_GetTarget(iType, sWebhookURL, sizeof(sWebhookURL), sThreadID, sizeof(sThreadID)))
		return;

	// Shared with any other queue pointing at the same webhook.
	if (fNow < RateGate_Get(sWebhookURL))
		return;

	// A message left over from a failed attempt is resent before anything new,
	// so the log order is preserved.
	if (g_Queues[iType].sInFlight[0] == '\0')
	{
		if (!Queue_BuildBatch(iType, g_Queues[iType].sInFlight, sizeof(WebhookQueue::sInFlight)))
			return;

		g_Queues[iType].iRetries = 0;
	}

	Queue_Send(iType, sWebhookURL, sThreadID);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Resolve a webhook's URL / thread settings. Returns false (and backs the queue
//          off) when the configuration cannot produce a valid request.
//----------------------------------------------------------------------------------------------------
static bool Queue_GetTarget(int iType, char[] sWebhookURL, int iURLLength, char[] sThreadID, int iThreadLength)
{
	switch (iType)
	{
		case WEBHOOK_ITEM:
		{
			strcopy(sWebhookURL, iURLLength, g_sItem_URL);
			strcopy(sThreadID, iThreadLength, g_sItem_ThreadID);
		}
		case WEBHOOK_ADMIN:
		{
			strcopy(sWebhookURL, iURLLength, g_sAdmin_URL);
			strcopy(sThreadID, iThreadLength, g_sAdmin_ThreadID);
		}
	}

	// "0" is the default value of the threadid cvars: thread mode is detected purely
	// from having a usable thread_id, there is no separate channel type toggle anymore.
	if (StrEqual(sThreadID, "0"))
		sThreadID[0] = '\0';

	if (sWebhookURL[0] == '\0')
	{
		Queue_HoldOff(iType, "no webhook URL configured");
		return false;
	}

	return true;
}

//----------------------------------------------------------------------------------------------------
// Purpose: A configuration problem does not fix itself. Stop trying for a while and
//          report it at most once per QUEUE_WARN_EVERY; the queue cap handles the backlog.
//----------------------------------------------------------------------------------------------------
static void Queue_HoldOff(int iType, const char[] sReason)
{
	float fNow = GetEngineTime();
	g_Queues[iType].fNextSend = fNow + QUEUE_WARN_EVERY;

	if (fNow - g_Queues[iType].fLastWarn < QUEUE_WARN_EVERY)
		return;

	g_Queues[iType].fLastWarn = fNow;
	Queue_LogError("[EW-Discord] %s webhook is not usable: %s.", (iType == WEBHOOK_ITEM) ? "Item" : "Admin", sReason);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Drain queued lines into one Discord message. Only lines sharing the same map
//          are merged, and the message never exceeds Discord's 2000 character limit.
//          Returns false when there is nothing to send.
//----------------------------------------------------------------------------------------------------
static bool Queue_BuildBatch(int iType, char[] sBuffer, int iLength)
{
	ArrayList hLines = g_Queues[iType].hLines;
	if (hLines.Length <= 0)
		return false;

	QueuedLine line;
	hLines.GetArray(0, line);

	char sHeader[192];
	FormatEx(sHeader, sizeof(sHeader), "`%s` *- %s*\n%s", line.sMap, line.sDate, CODEBLOCK_PREFIX);

	int iBudget = iLength - strlen(sHeader) - strlen(CODEBLOCK_SUFFIX) - 1;
	if (iBudget <= 0)
		return false;

	char sBody[WEBHOOK_MSG_MAX_SIZE];
	sBody[0] = '\0';
	int iUsed = 0;

	while (hLines.Length > 0)
	{
		QueuedLine next;
		hLines.GetArray(0, next);

		// A map change ends the batch: the header only describes one map.
		if (iUsed > 0 && !StrEqual(next.sMap, line.sMap))
			break;

		char sEntry[QUEUE_LINE_MAX + 32];
		FormatEx(sEntry, sizeof(sEntry), "%s%s | %s", (iUsed > 0) ? "\n" : "", next.sTime, next.sBody);

		int iEntryLen = strlen(sEntry);
		if (iUsed > 0 && iUsed + iEntryLen > iBudget)
			break;

		// First line alone over budget: truncate it rather than stalling the queue forever.
		if (iUsed == 0 && iEntryLen > iBudget)
		{
			sEntry[iBudget] = '\0';
			iEntryLen = iBudget;
		}

		StrCat(sBody, sizeof(sBody), sEntry);
		iUsed += iEntryLen;
		hLines.Erase(0);

		if (!g_bBatch)
			break;
	}

	if (iUsed <= 0)
		return false;

	FormatEx(sBuffer, iLength, "%s%s%s", sHeader, sBody, CODEBLOCK_SUFFIX);
	return true;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Fire the actual HTTP request for the message currently held in sInFlight.
//----------------------------------------------------------------------------------------------------
static void Queue_Send(int iType, const char[] sWebhookURL, const char[] sThreadID)
{
	Webhook webhook = new Webhook(g_Queues[iType].sInFlight);

	if (g_sUsername[0] != '\0')
		webhook.SetUsername(g_sUsername);
	if (g_sAvatar[0] != '\0')
		webhook.SetAvatarURL(g_sAvatar);

	g_Queues[iType].bBusy   = true;
	g_Queues[iType].fSentAt = GetEngineTime();
	strcopy(g_Queues[iType].sInFlightURL, sizeof(WebhookQueue::sInFlightURL), sWebhookURL);

	// Claimed before the reply comes back, so a sibling queue cannot fire into
	// the same window while this request is still open.
	RateGate_Set(sWebhookURL, GetEngineTime() + g_fRate);

	// Next free slot is offered to the other queue first.
	g_iPumpCursor = iType % (QUEUE_COUNT - 1);

	webhook.Execute(sWebhookURL, OnWebHookExecuted, iType, sThreadID);
	delete webhook;
}

public void OnWebHookExecuted(HTTPResponse response, any iType)
{
	if (iType < 1 || iType >= QUEUE_COUNT)
		return;

	g_Queues[iType].bBusy = false;

	// Earliest we may talk to this webhook again, even on success.
	g_Queues[iType].fNextSend = GetEngineTime() + g_fRate;
	RateGate_Set(g_Queues[iType].sInFlightURL, g_Queues[iType].fNextSend);

	// Transport-level failure (DNS, TLS, timeout): ripext hands us an invalid
	// response handle, and reading .Status off it would throw a native error.
	if (view_as<int>(response) == 0)
	{
		Queue_Retry(iType, view_as<HTTPStatus>(0), "no response");
		return;
	}

	HTTPStatus iStatus = response.Status;

	// 200 with ?wait=true, 204 without. Accept both regardless of thread mode:
	// which one Discord returns depends on the discordWebhookAPI version, and
	// treating a success as a failure is exactly what causes a retry storm.
	if (iStatus == HTTPStatus_OK || iStatus == HTTPStatus_NoContent)
	{
		g_Queues[iType].sInFlight[0] = '\0';
		g_Queues[iType].iRetries     = 0;
		return;
	}

	char sReason[64];
	FormatEx(sReason, sizeof(sReason), "HTTP %d", iStatus);
	Queue_Retry(iType, iStatus, sReason, response);
}

//----------------------------------------------------------------------------------------------------
// Purpose: Schedule a delayed retry of the in-flight message, or drop it once the
//          retry budget is exhausted. Never resends synchronously.
//----------------------------------------------------------------------------------------------------
static void Queue_Retry(int iType, HTTPStatus iStatus, const char[] sReason, HTTPResponse response = view_as<HTTPResponse>(0))
{
	// 4xx other than 429 will never succeed on retry (bad webhook, deleted thread,
	// payload rejected): retrying only burns into Discord's invalid-request ban budget.
	// Drop the message and also stop hammering for a while - a webhook that was
	// deleted would otherwise produce one failed request per tick forever.
	if (iStatus >= view_as<HTTPStatus>(400) && iStatus < view_as<HTTPStatus>(500) && iStatus != HTTPStatus_TooManyRequests)
	{
		g_Queues[iType].sInFlight[0] = '\0';
		g_Queues[iType].iRetries     = 0;
		Queue_HoldOff(iType, sReason);
		return;
	}

	if (g_Queues[iType].iRetries >= g_iRetry)
	{
		Queue_LogError("[EW-Discord] %s webhook failed after %d retries (%s), dropping the message.",
			(iType == WEBHOOK_ITEM) ? "Item" : "Admin", g_Queues[iType].iRetries, sReason);

		g_Queues[iType].sInFlight[0] = '\0';
		g_Queues[iType].iRetries     = 0;
		return;
	}

	g_Queues[iType].iRetries++;

	float fDelay = GetRetryDelay(response, g_Queues[iType].iRetries);
	g_Queues[iType].fNextSend = GetEngineTime() + fDelay;

	// A 429 is charged against the whole webhook, so every queue sharing it has to
	// wait - backing off only this thread would keep the bucket empty.
	RateGate_Set(g_Queues[iType].sInFlightURL, g_Queues[iType].fNextSend);

	// LogMessage, not PrintToServer: this used to be the console spam that stalled
	// the game thread once the retries started cascading.
	LogMessage("[EW-Discord] %s webhook failed (%s), retry %d/%d in %.1fs.",
		(iType == WEBHOOK_ITEM) ? "Item" : "Admin", sReason, g_Queues[iType].iRetries, g_iRetry, fDelay);
}

//----------------------------------------------------------------------------------------------------
// Purpose: How long to wait before retrying. Discord tells us on 429; otherwise we
//          back off exponentially rather than hammering the endpoint.
//----------------------------------------------------------------------------------------------------
static float GetRetryDelay(HTTPResponse response, int iNextRetry)
{
	float fDelay = 0.0;

	if (view_as<int>(response) != 0)
	{
		char sHeader[64];
		if (response.GetHeader("Retry-After", sHeader, sizeof(sHeader)))
			fDelay = StringToFloat(sHeader);

		if (fDelay <= 0.0 && response.GetHeader("X-RateLimit-Reset-After", sHeader, sizeof(sHeader)))
			fDelay = StringToFloat(sHeader);
	}

	// Exponential backoff: 2s, 4s, 8s, ...
	if (fDelay <= 0.0)
		fDelay = Pow(2.0, float(iNextRetry));

	if (fDelay < g_fRate)
		fDelay = g_fRate;

	if (fDelay > QUEUE_BACKOFF_MAX)
		fDelay = QUEUE_BACKOFF_MAX;

	return fDelay;
}

//----------------------------------------------------------------------------------------------------
// Purpose: Keep player-controlled text from escaping the Discord code block.
//----------------------------------------------------------------------------------------------------
static void SanitizeForCodeBlock(char[] sText, int iLength)
{
	ReplaceString(sText, iLength, "`", "'");
	ReplaceString(sText, iLength, "\n", " ");
	ReplaceString(sText, iLength, "\r", " ");
	ReplaceString(sText, iLength, "> ", ">");
	ReplaceString(sText, iLength, "/", "୵"); // Prevent URLs from being embedded
	ReplaceString(sText, iLength, "@", "ⓐ"); // Because it is a webhook, it bypasses the permission
	ReplaceString(sText, iLength, "\"", ""); // Prevent messages from being cut off
}
#endif

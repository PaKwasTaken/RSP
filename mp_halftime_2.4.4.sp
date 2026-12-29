// 2.4.4: Restricts halftime grenade cleanup to the three actual CS:S grenade
// weapons: HE, Flashbang and Smoke Grenade. Removes non-CS:S weapon classnames
// from carried-inventory and dropped-pickup cleanup. C4 remains handled separately.
// 2.4.3 full-inventory cleanup, post-respawn pass, and 2.4.2 RSP integration remain.

#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <sdktools_gamerules>
#include <cstrike>

#define HALFTIME_SECONDS 10
#define HALFTIME_HUD_CHANNEL 4

ConVar mp_halftime;
ConVar mp_maxrounds;
ConVar mp_startmoney;
ConVar mp_freezetime;

bool firsthalf = false;
bool swap = false;
bool mapHasBombTarget = false;
bool suppressTeamMessage[MAXPLAYERS + 1];

bool halftimeActive = false;
int halftimeCountdown = 0;
Handle halftimeTimer = null;

// Optional integration with RSP 8.0.20+. This native reports whether the team
// that is about to lose still has a Resurrection, Phoenix, Zombie, or Reviver
// respawn pending (including the narrow pre-player_death timing edge).
native bool RSP_HasPendingRespawnOnTeam(int team);

public Plugin myinfo =
{
    name = "[CS:S] mp_halftime",
    author = "GabenNewell (Bad Kitty) / PaK",
    description = "Determines whether the match switches sides in a halftime event.",
    version = "2.4.4",
    url = ""
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    MarkNativeAsOptional("RSP_HasPendingRespawnOnTeam");
    MarkNativeAsOptional("GetFeatureStatus");
    return APLRes_Success;
}

public void OnPluginStart()
{
    mp_halftime = CreateConVar(
        "mp_halftime",
        "1",
        "Determines whether the match switches sides in a halftime event.",
        FCVAR_NOTIFY,
        true,
        0.0,
        true,
        1.0
    );

    mp_maxrounds = FindConVar("mp_maxrounds");
    mp_startmoney = FindConVar("mp_startmoney");
    mp_freezetime = FindConVar("mp_freezetime");

    HookEvent("round_start", Event_RoundStart, EventHookMode_Pre);
    HookEvent("round_end", Event_RoundEnd, EventHookMode_PostNoCopy);
    HookEvent("player_team", Event_PlayerTeam, EventHookMode_Pre);
}

// Inline PL/EN localization: no mp_halftime.phrases.txt file is required.
bool IsPolishClient(int client)
{
    if (client < 1 || client > MaxClients || !IsClientInGame(client))
    {
        return false;
    }

    char languageCode[8];
    GetLanguageInfo(GetClientLanguage(client), languageCode, sizeof(languageCode));
    return StrEqual(languageCode, "pl", false);
}

public void OnMapStart()
{
    mapHasBombTarget = GameRules_GetProp("m_bMapHasBombTarget") != 0;

    firsthalf = false;
    swap = false;
    halftimeActive = false;
    halftimeCountdown = 0;

    for (int client = 1; client <= MaxClients; client++)
    {
        suppressTeamMessage[client] = false;
    }

    if (halftimeTimer != null)
    {
        delete halftimeTimer;
        halftimeTimer = null;
    }
}

public void OnMapEnd()
{
    if (halftimeTimer != null)
    {
        delete halftimeTimer;
        halftimeTimer = null;
    }

    firsthalf = false;
    swap = false;
    halftimeActive = false;
    halftimeCountdown = 0;
}

public void OnClientPutInServer(int client)
{
    suppressTeamMessage[client] = false;
}

public void OnClientDisconnect(int client)
{
    suppressTeamMessage[client] = false;
}

public Action Event_PlayerTeam(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));

    if (client > 0 && client <= MaxClients && suppressTeamMessage[client])
    {
        SetEventBroadcast(event, true);
        suppressTeamMessage[client] = false;
    }

    return Plugin_Continue;
}

public Action CS_OnTerminateRound(float &delay, CSRoundEndReason &reason)
{
    if (!GetConVarBool(mp_halftime))
        return Plugin_Continue;

    if (!firsthalf || halftimeActive)
        return Plugin_Continue;

    if (reason == CSRoundEnd_GameStart)
        return Plugin_Continue;

    // Do not start Halftime while RSP is still resolving a life-restoring power.
    // CTWin means the Terrorists were eliminated; TerroristWin means the CTs were.
    // RSP 8.0.20 also holds the native elimination, but this check is required
    // when this plugin's CS_OnTerminateRound listener runs before RSP's listener.
    if (HasRSPPendingRespawnForRoundEnd(reason))
        return Plugin_Continue;

    bool triggerHalftime = false;

    int roundsPlayed =
        CS_GetTeamScore(CS_TEAM_T) +
        CS_GetTeamScore(CS_TEAM_CT);

    int maxrounds = mp_maxrounds.IntValue;

    if (maxrounds != 0 && roundsPlayed == (maxrounds / 2))
    {
        triggerHalftime = true;
    }

    if (!triggerHalftime)
    {
        int timelimit;
        GetMapTimeLimit(timelimit);

        if (timelimit != 0)
        {
            int timeleft;
            GetMapTimeLeft(timeleft);

            if (timeleft <= (timelimit / 2))
            {
                triggerHalftime = true;
            }
        }
    }

    if (!triggerHalftime)
        return Plugin_Continue;

    swap = true;
    firsthalf = false;

    halftimeActive = true;
    halftimeCountdown = HALFTIME_SECONDS;

    delay = float(HALFTIME_SECONDS);

    StartHalftimeFreeze();
    ShowCountdown();

    if (halftimeTimer != null)
    {
        delete halftimeTimer;
        halftimeTimer = null;
    }

    halftimeTimer = CreateTimer(
        1.0,
        Timer_HalftimeCountdown,
        _,
        TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE
    );

    return Plugin_Changed;
}

bool HasRSPPendingRespawnForRoundEnd(CSRoundEndReason reason)
{
    if (!CanTestFeatures() ||
        GetFeatureStatus(FeatureType_Native, "RSP_HasPendingRespawnOnTeam") != FeatureStatus_Available)
        return false;

    if (reason == CSRoundEnd_CTWin)
    {
        return RSP_HasPendingRespawnOnTeam(CS_TEAM_T);
    }

    if (reason == CSRoundEnd_TerroristWin)
    {
        return RSP_HasPendingRespawnOnTeam(CS_TEAM_CT);
    }

    return false;
}

public Action Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    int totalScore =
        CS_GetTeamScore(CS_TEAM_T) +
        CS_GetTeamScore(CS_TEAM_CT);

    if (totalScore == 0 && !swap)
    {
        firsthalf = true;
    }

    if (swap)
    {
        SwitchSides();
        swap = false;
        EndHalftime();
        RequestFrame(StartNormalFreeze, 0);
    }

    return Plugin_Continue;
}

public void Event_RoundEnd(Event event, const char[] name, bool dontBroadcast)
{
    if (!halftimeActive)
        return;

    SetTeamScore(
        CS_TEAM_T,
        CS_GetTeamScore(CS_TEAM_T)
    );

    SetTeamScore(
        CS_TEAM_CT,
        CS_GetTeamScore(CS_TEAM_CT)
    );

    ShowScoreboard(true);
}

public Action Timer_HalftimeCountdown(Handle timer)
{
    if (!halftimeActive)
    {
        halftimeTimer = null;
        return Plugin_Stop;
    }

    halftimeCountdown--;

    if (halftimeCountdown <= 0)
    {
        halftimeTimer = null;
        return Plugin_Stop;
    }

    ShowCountdown();

    return Plugin_Continue;
}

public Action OnPlayerRunCmd(
    int client,
    int &buttons,
    int &impulse,
    float vel[3],
    float angles[3],
    int &weapon,
    int &subtype,
    int &cmdnum,
    int &tickcount,
    int &seed,
    int mouse[2]
)
{
    if (!halftimeActive)
        return Plugin_Continue;

    if (!IsClientInGame(client))
        return Plugin_Continue;

    buttons &= ~IN_ATTACK;
    buttons &= ~IN_ATTACK2;

    return Plugin_Changed;
}

void StartHalftimeFreeze()
{
    GameRules_SetProp(
        "m_bFreezePeriod",
        1
    );

    GameRules_SetPropFloat(
        "m_fRoundStartTime",
        GetGameTime() + float(HALFTIME_SECONDS) + 0.5
    );

    float zeroVelocity[3] =
    {
        0.0,
        0.0,
        0.0
    };

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client))
            continue;

        if (!IsPlayerAlive(client))
            continue;

        TeleportEntity(
            client,
            NULL_VECTOR,
            NULL_VECTOR,
            zeroVelocity
        );
    }
}

public void StartNormalFreeze(any data)
{
    float freezeTime = mp_freezetime.FloatValue;

    if (freezeTime <= 0.0)
    {
        GameRules_SetProp(
            "m_bFreezePeriod",
            0
        );

        return;
    }

    GameRules_SetProp(
        "m_bFreezePeriod",
        1
    );

    GameRules_SetPropFloat(
        "m_fRoundStartTime",
        GetGameTime() + freezeTime
    );

    float zeroVelocity[3] =
    {
        0.0,
        0.0,
        0.0
    };

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client))
            continue;

        if (!IsPlayerAlive(client))
            continue;

        TeleportEntity(
            client,
            NULL_VECTOR,
            NULL_VECTOR,
            zeroVelocity
        );
    }
}

void ShowCountdown()
{
    SetHudTextParams(
        -1.0,
        0.31,
        1.1,
        255,
        255,
        255,
        255
    );

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client))
            continue;

        char countdownText[128];
        if (IsPolishClient(client))
        {
            Format(countdownText, sizeof(countdownText), "Zmiana stron za %d s", halftimeCountdown);
        }
        else
        {
            Format(countdownText, sizeof(countdownText), "Switching sides in %d seconds", halftimeCountdown);
        }

        ShowHudText(
            client,
            HALFTIME_HUD_CHANNEL,
            "%s",
            countdownText
        );
    }
}

void EndHalftime()
{
    halftimeActive = false;
    halftimeCountdown = 0;

    if (halftimeTimer != null)
    {
        delete halftimeTimer;
        halftimeTimer = null;
    }

    SetHudTextParams(
        -1.0,
        0.31,
        0.1,
        255,
        255,
        255,
        255
    );

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client))
            continue;

        ShowHudText(
            client,
            HALFTIME_HUD_CHANNEL,
            " "
        );
    }

    ShowScoreboard(false);
}

void ShowScoreboard(bool show)
{
    int clients[MAXPLAYERS + 1];
    int count = 0;

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client))
            continue;

        if (IsFakeClient(client))
            continue;

        clients[count] = client;
        count++;
    }

    if (count == 0)
        return;

    Handle msg = StartMessage(
        "VGUIMenu",
        clients,
        count,
        USERMSG_RELIABLE | USERMSG_BLOCKHOOKS
    );

    if (msg == INVALID_HANDLE)
        return;

    BfWriteString(
        msg,
        "scores"
    );

    BfWriteByte(
        msg,
        show ? 1 : 0
    );

    BfWriteByte(
        msg,
        0
    );

    EndMessage();
}

void SwitchSides()
{
    int startmoney = mp_startmoney.IntValue;

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client))
            continue;

        int team = GetClientTeam(client);

        if (team <= CS_TEAM_SPECTATOR)
            continue;

        // Remove all carried grenades before the team change/respawn. A player can
        // hold several grenade weapon entities at once, while GetPlayerWeaponSlot()
        // exposes only the first entity in a slot. Enumerate the complete inventory.
        RemoveClientGrenades(client);

        for (int weapon, i = 0; i < 5; i++)
        {
            while ((weapon = GetPlayerWeaponSlot(client, i)) != -1)
            {
                RemovePlayerItem(client, weapon);

                // C4 and any grenade still exposed through the single-slot API must
                // be destroyed rather than left as a dropped/pickup weapon entity.
                if (i == CS_SLOT_C4 || i == CS_SLOT_GRENADE)
                {
                    AcceptEntityInput(weapon, "Kill");
                }
            }
        }

        SetEntProp(
            client,
            Prop_Send,
            "m_ArmorValue",
            0
        );

        SetEntProp(
            client,
            Prop_Send,
            "m_bHasHelmet",
            0
        );

        SetEntProp(
            client,
            Prop_Send,
            "m_bHasDefuser",
            0
        );

        SetEntProp(
            client,
            Prop_Send,
            "m_iAccount",
            startmoney
        );

        suppressTeamMessage[client] = true;

        if (team == CS_TEAM_T)
        {
            CS_SwitchTeam(
                client,
                CS_TEAM_CT
            );
        }
        else if (team == CS_TEAM_CT)
        {
            CS_SwitchTeam(
                client,
                CS_TEAM_T
            );
        }

        CS_RespawnPlayer(client);
    }

    // Run after all immediate respawns. This catches any grenade weapon entities
    // recreated by the game's spawn/loadout processing and clears loose pickups too.
    RequestFrame(Frame_CleanupHalftimeGrenades, 0);

    int terroristScore =
        CS_GetTeamScore(CS_TEAM_T);

    int counterTerroristScore =
        CS_GetTeamScore(CS_TEAM_CT);

    CS_SetTeamScore(
        CS_TEAM_T,
        counterTerroristScore
    );

    CS_SetTeamScore(
        CS_TEAM_CT,
        terroristScore
    );

    SetTeamScore(
        CS_TEAM_T,
        CS_GetTeamScore(CS_TEAM_T)
    );

    SetTeamScore(
        CS_TEAM_CT,
        CS_GetTeamScore(CS_TEAM_CT)
    );

    if (!mapHasBombTarget)
        return;

    int terrorists[MAXPLAYERS + 1];
    int terroristCount = 0;

    for (int client = 1; client <= MaxClients; client++)
    {
        if (!IsClientInGame(client))
            continue;

        if (!IsPlayerAlive(client))
            continue;

        if (GetClientTeam(client) != CS_TEAM_T)
            continue;

        terrorists[terroristCount] = client;
        terroristCount++;
    }

    if (terroristCount == 0)
        return;

    int randomTerrorist =
        terrorists[
            GetRandomInt(
                0,
                terroristCount - 1
            )
        ];

    GivePlayerItem(
        randomTerrorist,
        "weapon_c4"
    );
}

// CSS can keep multiple grenade weapons in m_hMyWeapons simultaneously. The
// slot helper is not sufficient for a complete purge, so inspect every inventory
// entry and destroy matching grenade entities after detaching them from the client.
void RemoveClientGrenades(int client)
{
    if (client < 1 || client > MaxClients || !IsClientInGame(client))
    {
        return;
    }

    if (!HasEntProp(client, Prop_Send, "m_hMyWeapons"))
    {
        return;
    }

    int weaponCount = GetEntPropArraySize(client, Prop_Send, "m_hMyWeapons");
    for (int index = 0; index < weaponCount; index++)
    {
        int weapon = GetEntPropEnt(client, Prop_Send, "m_hMyWeapons", index);
        if (weapon <= MaxClients || !IsValidEntity(weapon))
        {
            continue;
        }

        char classname[64];
        if (!GetEntityClassname(weapon, classname, sizeof(classname)) ||
            !IsGrenadeWeaponClass(classname))
        {
            continue;
        }

        RemovePlayerItem(client, weapon);
        AcceptEntityInput(weapon, "Kill");
    }
}

bool IsGrenadeWeaponClass(const char[] classname)
{
    return StrEqual(classname, "weapon_hegrenade", false) ||
        StrEqual(classname, "weapon_flashbang", false) ||
        StrEqual(classname, "weapon_smokegrenade", false);
}

public void Frame_CleanupHalftimeGrenades(any data)
{
    // Players and bots are both covered by IsClientInGame(). The second pass is
    // deliberately after CS_RespawnPlayer() so no stale round grenade survives.
    for (int client = 1; client <= MaxClients; client++)
    {
        if (IsClientInGame(client))
        {
            RemoveClientGrenades(client);
        }
    }

    // Remove any dropped grenade weapon pickups left in the world as well.
    static const char grenadeClasses[][] =
    {
        "weapon_hegrenade",
        "weapon_flashbang",
        "weapon_smokegrenade"
    };

    for (int type = 0; type < sizeof(grenadeClasses); type++)
    {
        int entity = -1;
        while ((entity = FindEntityByClassname(entity, grenadeClasses[type])) != -1)
        {
            AcceptEntityInput(entity, "Kill");
        }
    }
}


#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>

#define PLUGIN_VERSION "4.1"

#define DEFAULT_KILL_REWARD 300
#define SMG_KILL_REWARD 600
#define SHOTGUN_KILL_REWARD 900
#define KNIFE_KILL_REWARD 1500
#define AWP_KILL_REWARD 100

#define OBJECTIVE_REWARD 300

#define VANILLA_TEAMKILL_PENALTY 3300
#define CS2_TEAMKILL_PENALTY 300

#define MAX_CASH 16000

int g_iAccountOffset = -1;

public Plugin myinfo =
{
    name = "CS2 Economy System For CS:S",
    author = "PaK",
    description = "CS2-style competitive cash rewards for killing and defusing/planting for Counter-Strike: Source.",
    version = PLUGIN_VERSION,
    url = ""
};

public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_CSS)
    {
        SetFailState("This plugin is designed for Counter-Strike: Source only.");
    }

    g_iAccountOffset = FindSendPropInfo("CCSPlayer", "m_iAccount");

    if (g_iAccountOffset == -1)
    {
        SetFailState("Unable to find CCSPlayer::m_iAccount.");
    }

    HookEvent("player_death", Event_PlayerDeath, EventHookMode_Pre);
    HookEvent("bomb_planted", Event_BombPlanted, EventHookMode_Post);
    HookEvent("bomb_defused", Event_BombDefused, EventHookMode_Post);
}

// ============================================================================
// KILL REWARDS
// ============================================================================

public Action Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    int victim = GetClientOfUserId(event.GetInt("userid"));
    int attacker = GetClientOfUserId(event.GetInt("attacker"));

    if (!IsValidPlayer(victim) || !IsValidPlayer(attacker) || victim == attacker)
    {
        return Plugin_Continue;
    }

    int attackerTeam = GetClientTeam(attacker);
    int victimTeam = GetClientTeam(victim);

    if ((attackerTeam != 2 && attackerTeam != 3) || (victimTeam != 2 && victimTeam != 3))
    {
        return Plugin_Continue;
    }

    if (!HasEntProp(attacker, Prop_Send, "m_iAccount"))
    {
        return Plugin_Continue;
    }

    if (attackerTeam == victimTeam)
    {
        HandleTeamKill(attacker);
        return Plugin_Continue;
    }

    if (IsPlayerVIP(victim))
    {
        return Plugin_Continue;
    }

    char weapon[32];
    event.GetString("weapon", weapon, sizeof(weapon));

    int reward = GetKillReward(weapon);

    if (reward == DEFAULT_KILL_REWARD)
    {
        return Plugin_Continue;
    }

    int currentMoney = GetEntProp(attacker, Prop_Send, "m_iAccount");
    currentMoney = ClampMoney(currentMoney);

    int desiredMoney = ClampMoney(currentMoney + reward);
    int preRewardMoney = desiredMoney - DEFAULT_KILL_REWARD;

    if (preRewardMoney < 0)
    {
        SetEntData(attacker, g_iAccountOffset, preRewardMoney, 4, true);
    }
    else
    {
        SetEntProp(attacker, Prop_Send, "m_iAccount", preRewardMoney);
    }

    return Plugin_Continue;
}

// ============================================================================
// PLANT / DEFUSE MONEY
// ============================================================================

public void Event_BombPlanted(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));

    if (!IsValidPlayer(client))
    {
        return;
    }

    AddMoney(client, OBJECTIVE_REWARD);
}

public void Event_BombDefused(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));

    if (!IsValidPlayer(client))
    {
        return;
    }

    AddMoney(client, OBJECTIVE_REWARD);
}

void AddMoney(int client, int amount)
{
    if (!IsValidPlayer(client) || amount <= 0)
    {
        return;
    }

    if (!HasEntProp(client, Prop_Send, "m_iAccount"))
    {
        return;
    }

    int money = GetEntProp(client, Prop_Send, "m_iAccount");
    money = ClampMoney(money);

    money = ClampMoney(money + amount);

    SetEntProp(client, Prop_Send, "m_iAccount", money);
}

// ============================================================================
// TEAMMATE KILL MONEY
// ============================================================================

void HandleTeamKill(int attacker)
{
    int currentMoney = GetEntProp(attacker, Prop_Send, "m_iAccount");
    currentMoney = ClampMoney(currentMoney);

    int adjustedMoney = currentMoney + (VANILLA_TEAMKILL_PENALTY - CS2_TEAMKILL_PENALTY);

    SetEntData(attacker, g_iAccountOffset, adjustedMoney, 4, true);
}

// ============================================================================
// HELPERS
// ============================================================================

bool IsPlayerVIP(int client)
{
    if (HasEntProp(client, Prop_Send, "m_bIsVIP"))
    {
        return GetEntProp(client, Prop_Send, "m_bIsVIP") != 0;
    }

    if (HasEntProp(client, Prop_Data, "m_bIsVIP"))
    {
        return GetEntProp(client, Prop_Data, "m_bIsVIP") != 0;
    }

    return false;
}

bool IsValidPlayer(int client)
{
    return client >= 1 && client <= MaxClients && IsClientInGame(client);
}

int ClampMoney(int money)
{
    if (money < 0)
    {
        return 0;
    }

    if (money > MAX_CASH)
    {
        return MAX_CASH;
    }

    return money;
}

int GetKillReward(const char[] weapon)
{
    if (StrEqual(weapon, "knife", false))
    {
        return KNIFE_KILL_REWARD;
    }

    if (StrEqual(weapon, "awp", false))
    {
        return AWP_KILL_REWARD;
    }

    if (StrEqual(weapon, "m3", false)
        || StrEqual(weapon, "xm1014", false))
    {
        return SHOTGUN_KILL_REWARD;
    }

    if (StrEqual(weapon, "mac10", false)
        || StrEqual(weapon, "tmp", false)
        || StrEqual(weapon, "mp5navy", false)
        || StrEqual(weapon, "ump45", false)
        || StrEqual(weapon, "p90", false))
    {
        return SMG_KILL_REWARD;
    }

    return DEFAULT_KILL_REWARD;
}
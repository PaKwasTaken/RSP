#pragma semicolon 1
#pragma newdecls required
 
#include <sourcemod>
#include <sdktools>
#include <cstrike>
 
#define PLUGIN_VERSION "1.1"
 
#define HEGRENADE_AMMO_OFFSET 44
#define FLASHBANG_AMMO_OFFSET 48
#define SMOKEGRENADE_AMMO_OFFSET 52
#define CSS_WEAPON_ARRAY_SIZE 48
 
int g_iAmmoOffset = -1;
bool g_bDropped[MAXPLAYERS + 1];
 
public Plugin myinfo =
{
    name = "CS:S Drop All Grenades",
    author = "PaK",
    description = "Drops every HE grenade, flashbang and smoke grenade a player has on any death while preserving live grenade behavior.",
    version = PLUGIN_VERSION,
    url = ""
};
 
public void OnPluginStart()
{
    if (GetEngineVersion() != Engine_CSS)
    {
        SetFailState("This plugin is designed for Counter-Strike: Source only.");
    }
 
    g_iAmmoOffset = FindSendPropInfo("CCSPlayer", "m_iAmmo");
 
    if (g_iAmmoOffset == -1)
    {
        SetFailState("Unable to find CCSPlayer::m_iAmmo.");
    }
 
    HookEvent("player_hurt", Event_PlayerHurt);
    HookEvent("player_death", Event_PlayerDeath, EventHookMode_Pre);
    HookEvent("player_spawn", Event_PlayerSpawn);
 
    AddCommandListener(Command_Kill, "kill");
    AddCommandListener(Command_Kill, "explode");
 
    for (int client = 1; client <= MaxClients; client++)
    {
        g_bDropped[client] = false;
    }
}
 
public void OnClientDisconnect(int client)
{
    g_bDropped[client] = false;
}
 
public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
 
    if (IsValidClient(client))
    {
        g_bDropped[client] = false;
    }
}
 
public void Event_PlayerHurt(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
 
    if (!IsValidClient(client) || g_bDropped[client])
    {
        return;
    }
 
    if (GetClientHealth(client) <= 0)
    {
        DropAllGrenades(client);
    }
}
 
public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
 
    if (!IsValidClient(client) || g_bDropped[client])
    {
        return;
    }
 
    DropAllGrenades(client);
}
 
public Action Command_Kill(int client, const char[] command, int args)
{
    if (!IsValidClient(client) || !IsPlayerAlive(client) || g_bDropped[client])
    {
        return Plugin_Continue;
    }
 
    DropAllGrenades(client);
    ForcePlayerSuicide(client);
 
    return Plugin_Handled;
}
 
void DropAllGrenades(int client)
{
    if (!IsValidClient(client) || g_bDropped[client])
    {
        return;
    }

    g_bDropped[client] = true;

    int hegrenades = GetEntData(client, g_iAmmoOffset + HEGRENADE_AMMO_OFFSET);
    int flashbangs = GetEntData(client, g_iAmmoOffset + FLASHBANG_AMMO_OFFSET);
    int smokegrenades = GetEntData(client, g_iAmmoOffset + SMOKEGRENADE_AMMO_OFFSET);

    int activeWeapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    bool activeGrenadeLive = IsLiveGrenade(activeWeapon);

    char activeClassname[32];

    if (activeGrenadeLive && IsValidEntity(activeWeapon))
    {
        GetEntityClassname(activeWeapon, activeClassname, sizeof(activeClassname));

        if (StrEqual(activeClassname, "weapon_hegrenade", false))
        {
            hegrenades -= 2;

            if (hegrenades < 0)
            {
                hegrenades = 0;
            }
        }
        else if (StrEqual(activeClassname, "weapon_flashbang", false))
        {
            flashbangs -= 2;

            if (flashbangs < 0)
            {
                flashbangs = 0;
            }
        }
        else if (StrEqual(activeClassname, "weapon_smokegrenade", false))
        {
            smokegrenades -= 2;

            if (smokegrenades < 0)
            {
                smokegrenades = 0;
            }
        }
    }

    for (int i = 0; i < CSS_WEAPON_ARRAY_SIZE; i++)
    {
        int weapon = GetEntPropEnt(client, Prop_Send, "m_hMyWeapons", i);

        if (weapon <= MaxClients || !IsValidEntity(weapon) || weapon == activeWeapon)
        {
            continue;
        }

        char classname[32];
        GetEntityClassname(weapon, classname, sizeof(classname));

        if (!IsGrenadeClass(classname))
        {
            continue;
        }

        CS_DropWeapon(client, weapon, false);

        if (IsValidEntity(weapon))
        {
            RemoveEdict(weapon);
        }
    }

    SpawnGrenades(client, "weapon_hegrenade", hegrenades);
    SpawnGrenades(client, "weapon_flashbang", flashbangs);
    SpawnGrenades(client, "weapon_smokegrenade", smokegrenades);
}
 
bool IsLiveGrenade(int weapon)
{
    if (weapon <= MaxClients || !IsValidEntity(weapon))
    {
        return false;
    }
 
    if (!IsGrenadeEntity(weapon))
    {
        return false;
    }
 
    if (HasEntProp(weapon, Prop_Send, "m_bPinPulled")
        && GetEntProp(weapon, Prop_Send, "m_bPinPulled") != 0)
    {
        return true;
    }
 
    if (HasEntProp(weapon, Prop_Send, "m_fThrowTime")
        && GetEntPropFloat(weapon, Prop_Send, "m_fThrowTime") > 0.0)
    {
        return true;
    }
 
    return false;
}
 
bool IsGrenadeEntity(int entity)
{
    if (!IsValidEntity(entity))
    {
        return false;
    }
 
    char classname[32];
    GetEntityClassname(entity, classname, sizeof(classname));
 
    return IsGrenadeClass(classname);
}
 
bool IsGrenadeClass(const char[] classname)
{
    return StrEqual(classname, "weapon_hegrenade", false)
        || StrEqual(classname, "weapon_flashbang", false)
        || StrEqual(classname, "weapon_smokegrenade", false);
}
 
void SpawnGrenades(int client, const char[] classname, int amount)
{
    if (amount <= 0)
    {
        return;
    }
 
    float position[3];
    GetClientAbsOrigin(client, position);
 
    for (int i = 0; i < amount; i++)
    {
        int entity = CreateEntityByName(classname);
 
        if (entity == -1)
        {
            continue;
        }
 
        float dropPosition[3];
        dropPosition[0] = position[0];
        dropPosition[1] = position[1];
        dropPosition[2] = position[2] + 10.0 + (float(i) * 10.0);
 
        if (!DispatchSpawn(entity))
        {
            RemoveEdict(entity);
            continue;
        }
 
        TeleportEntity(entity, dropPosition, NULL_VECTOR, NULL_VECTOR);
    }
}
 
bool IsValidClient(int client)
{
    return client >= 1 && client <= MaxClients && IsClientInGame(client);
}
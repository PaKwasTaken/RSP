#include <sourcemod>
#include <sdktools>
#include <sdkhooks>

#pragma newdecls required

#define PLUGIN_VERSION "3.9.9"
// 3.9.9: Frees the DataPack if CreateDataTimer cannot allocate its timer, preventing a rare allocation leak on timer-creation failure.
// 3.9.8: Restricts shared m_iAmmo synchronization to the active weapon, guards grenade-refill DataPack creation, and rejects negative magazine-transfer requests.
// 3.9.7: Adds CS2Mag_RemoveOwnedWeaponReserveMagazines for RSP Emptyer. It validates inventory ownership, supports inactive owned firearms, updates the shared engine ammo value only when that weapon is active, and preserves deferred reload-loss handling. The existing active-only removal native and transfer API remain unchanged.
// 3.9.6: Adds CS2Mag_TransferReserveMagazines for RSP Entropy/Leech. The transfer is atomic, moves per-weapon reserve magazines between two players’ currently held firearms, supports amount=0 for all reserve magazines, and refuses while either weapon is reloading or infinite-magazine mode is active.
#define MAX_WEAPON_ENTITIES 2048
#define SHOTGUN_RESERVE 32
#define GRENADE_REFILL_DELAY 0.50
#define GRENADE_TYPE_NONE 0
#define GRENADE_TYPE_HE 1
#define GRENADE_TYPE_FLASH 2
#define GRENADE_TYPE_SMOKE 3
#define HEGRENADE_AMMO 11
#define FLASHBANG_AMMO 12
#define SMOKEGRENADE_AMMO 13

int g_iWeaponMags[MAX_WEAPON_ENTITIES] = { -1, ... };
int g_iEntropyPendingMagazineLoss[MAX_WEAPON_ENTITIES] = { 0, ... };
bool g_bIsReloading[MAX_WEAPON_ENTITIES] = { false, ... };
int g_iClipBeforeReload[MAX_WEAPON_ENTITIES] = { 0, ... };
int g_iReloadEngineAmmoBefore[MAX_WEAPON_ENTITIES] = { -1, ... };
int g_iLastActiveWeapon[MAXPLAYERS + 1];
bool g_bInfiniteMagazines;
ConVar g_cvInfiniteAmmo;
int g_iGrenadeLifeSerial[MAXPLAYERS + 1];

public Plugin myinfo =
{
    name = "CS2 Magazine System for CS:S",
    author = "PaK",
    description = "CS2-style magazine reserve system for CS:S with reserve transfer API",
    version = PLUGIN_VERSION
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    CreateNative("CS2Mag_SetInfiniteMode", Native_SetInfiniteMode);
    CreateNative("CS2Mag_RemoveReserveMagazines", Native_RemoveReserveMagazines);
    CreateNative("CS2Mag_RemoveOwnedWeaponReserveMagazines", Native_RemoveOwnedWeaponReserveMagazines);
    CreateNative("CS2Mag_TransferReserveMagazines", Native_TransferReserveMagazines);
    RegPluginLibrary("cs2_magazine_system");
    return APLRes_Success;
}

public void OnPluginStart()
{
    HookEvent("player_spawn", Event_PlayerSpawn);
    HookEvent("round_start", Event_RoundStart);
    HookEvent("weapon_fire", Event_GrenadeWeaponFire, EventHookMode_Post);
    HookEvent("hegrenade_detonate", Event_GrenadeHEDetonate, EventHookMode_Post);
    HookEvent("player_death", Event_GrenadePlayerDeath, EventHookMode_Post);
    HookEvent("round_start", Event_GrenadeRoundStart, EventHookMode_Post);

    g_cvInfiniteAmmo = FindConVar("sv_infinite_ammo");

    for (int i = 1; i <= MaxClients; i++)
    {
        g_iLastActiveWeapon[i] = 0;
        if (IsClientInGame(i))
        {
            SDKHook(i, SDKHook_WeaponEquipPost, OnWeaponEquipPost);
        }
    }
}

public void OnMapStart()
{
    g_bInfiniteMagazines = false;
    ResetAllWeaponStates();

    for (int client = 1; client <= MaxClients; client++)
    {
        g_iLastActiveWeapon[client] = 0;
    }
}

public void OnMapEnd()
{
    g_bInfiniteMagazines = false;
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
    ResetAllWeaponStates();
}

public void OnClientPutInServer(int client)
{
    if (client > 0 && client <= MaxClients)
    {
        g_iLastActiveWeapon[client] = 0;
        SDKHook(client, SDKHook_WeaponEquipPost, OnWeaponEquipPost);
    }
}

public void OnClientDisconnect(int client)
{
    if (client > 0 && client <= MaxClients)
    {
        g_iLastActiveWeapon[client] = 0;
    }
}

public void OnEntityDestroyed(int entity)
{
    if (entity > 0 && entity < MAX_WEAPON_ENTITIES)
    {
        g_iWeaponMags[entity] = -1;
        g_iEntropyPendingMagazineLoss[entity] = 0;
        ClearReloadTracking(entity);
    }
}

public Action Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));

    if (client > 0 && IsClientInGame(client) && IsPlayerAlive(client))
    {
        ClearClientReloadTracking(client);
        g_iLastActiveWeapon[client] = 0;

        int userid = GetClientUserId(client);
        CreateTimer(0.1, Timer_RefreshPlayerAmmo, userid, TIMER_FLAG_NO_MAPCHANGE);
        RequestFrame(Frame_RefreshPlayerAmmo, userid);
    }

    return Plugin_Continue;
}

public void OnWeaponEquipPost(int client, int weapon)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client))
    {
        return;
    }

    if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon))
    {
        return;
    }

    // An equipped weapon must not inherit an in-progress reload transaction
    // from a previous owner or interrupted drop/pickup sequence.
    if (g_bIsReloading[weapon])
    {
        ClearReloadTracking(weapon);
        ApplyPendingEntropyMagazineLoss(client, weapon);
    }

    if (g_bInfiniteMagazines && IsShotgun(weapon))
    {
        SetShotgunReserve(client, weapon);
        return;
    }

    int maxClip = GetWeaponMaxClip(weapon);
    if (maxClip == -1)
    {
        return;
    }

    if (g_iWeaponMags[weapon] == -1 || (g_bInfiniteMagazines && g_iWeaponMags[weapon] <= 0))
    {
        g_iWeaponMags[weapon] = GetDefaultCS2MagCount(weapon);
    }

    UpdateEngineAmmo(client, weapon);
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client))
    {
        return Plugin_Continue;
    }

    int activeWeapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");

    // Resolve a reload on the previous weapon before the shared m_iAmmo array can
    // be overwritten for the newly selected weapon. This also clears interrupted
    // reload transactions instead of leaving stale per-entity state behind.
    int previousWeapon = g_iLastActiveWeapon[client];
    if (previousWeapon != activeWeapon)
    {
        if (previousWeapon > 0 && previousWeapon < MAX_WEAPON_ENTITIES &&
            IsValidEntity(previousWeapon) && g_bIsReloading[previousWeapon])
        {
            bool previousInReload = false;
            if (HasEntProp(previousWeapon, Prop_Data, "m_bInReload"))
            {
                previousInReload = view_as<bool>(GetEntProp(previousWeapon, Prop_Data, "m_bInReload"));
            }

            int previousClip = GetEntProp(previousWeapon, Prop_Send, "m_iClip1");
            int previousEngineAmmo = GetWeaponReserveAmmo(client, previousWeapon);
            ResolveReloadTransaction(client, previousWeapon, previousClip, previousInReload,
                previousEngineAmmo, false, true);
        }

        g_iLastActiveWeapon[client] = activeWeapon;
    }

    if (activeWeapon <= 0 || activeWeapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(activeWeapon))
    {
        return Plugin_Continue;
    }

    if (g_bInfiniteMagazines && IsShotgun(activeWeapon))
    {
        SetShotgunReserve(client, activeWeapon);
        return Plugin_Continue;
    }

    int maxClip = GetWeaponMaxClip(activeWeapon);
    if (maxClip == -1 || !HasEntProp(activeWeapon, Prop_Send, "m_iClip1"))
    {
        return Plugin_Continue;
    }

    bool bInReload = false;
    if (HasEntProp(activeWeapon, Prop_Data, "m_bInReload"))
    {
        bInReload = view_as<bool>(GetEntProp(activeWeapon, Prop_Data, "m_bInReload"));
    }

    int currentClip = GetEntProp(activeWeapon, Prop_Send, "m_iClip1");
    int engineReserve = GetWeaponReserveAmmo(client, activeWeapon);

    if (g_iWeaponMags[activeWeapon] == -1 || (g_bInfiniteMagazines && g_iWeaponMags[activeWeapon] <= 0))
    {
        g_iWeaponMags[activeWeapon] = GetDefaultCS2MagCount(activeWeapon);
    }

    if (bInReload && !g_bIsReloading[activeWeapon])
    {
        if (!g_bInfiniteMagazines && g_iWeaponMags[activeWeapon] <= 0)
        {
            // No replacement magazine: cancel the engine's empty reload attempt.
            SetEntProp(activeWeapon, Prop_Data, "m_bInReload", 0);
            UpdateEngineAmmo(client, activeWeapon);
            return Plugin_Continue;
        }

        g_iClipBeforeReload[activeWeapon] = currentClip;

        // The logical magazine count is the reserve we want Source to transfer as
        // placeholder rounds. Set it once at reload start, then let the engine own
        // the value until the transfer completes.
        g_iReloadEngineAmmoBefore[activeWeapon] = g_iWeaponMags[activeWeapon];
        SetWeaponReserveAmmo(client, activeWeapon, g_iReloadEngineAmmoBefore[activeWeapon]);
        g_bIsReloading[activeWeapon] = true;
    }
    else if (g_bIsReloading[activeWeapon])
    {
        ResolveReloadTransaction(client, activeWeapon, currentClip, bInReload,
            engineReserve, true, false);
    }

    // Update only outside the reload transaction. UpdateEngineAmmo also protects
    // pending reloads when called by a spawn refresh or an external native.
    UpdateEngineAmmo(client, activeWeapon);
    return Plugin_Continue;
}

void ResolveReloadTransaction(int client, int weapon, int currentClip, bool bInReload,
    int engineReserve, bool updateReserve, bool forceCancel)
{
    if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon) || !g_bIsReloading[weapon])
    {
        return;
    }

    int maxClip = GetWeaponMaxClip(weapon);
    if (maxClip <= 0 || !HasEntProp(weapon, Prop_Send, "m_iClip1"))
    {
        ClearReloadTracking(weapon);
        return;
    }

    int clipBefore = g_iClipBeforeReload[weapon];
    int nativeReserveBefore = g_iReloadEngineAmmoBefore[weapon];
    bool reserveConsumed = nativeReserveBefore > 0 && engineReserve >= 0 && engineReserve < nativeReserveBefore;
    bool clipReceivedAmmo = currentClip > clipBefore && !bInReload;

    // Either signal indicates that the engine transferred native reserve ammo into
    // the clip. Reserve consumption is essential for the 1-magazine + held-fire
    // case, where one loaded round can be fired before we see a net clip increase.
    if (reserveConsumed || clipReceivedAmmo)
    {
        int freeSpace = maxClip - clipBefore;
        if (freeSpace < 0)
        {
            freeSpace = 0;
        }

        int roundsLoaded = nativeReserveBefore;
        if (roundsLoaded <= 0)
        {
            roundsLoaded = g_iWeaponMags[weapon];
        }
        if (roundsLoaded > freeSpace)
        {
            roundsLoaded = freeSpace;
        }
        if (roundsLoaded < 0)
        {
            roundsLoaded = 0;
        }

        // The engine temporarily topped up the old clip with N native rounds.
        // Translate that state to a full CS2-style magazine, subtracting any shots
        // already fired in the same command window (including held-fire reload end).
        int netClipChange = currentClip - clipBefore;
        int shotsAfterReload = roundsLoaded - netClipChange;
        if (shotsAfterReload < 0)
        {
            shotsAfterReload = 0;
        }
        if (shotsAfterReload > maxClip)
        {
            shotsAfterReload = maxClip;
        }

        int targetClip = maxClip - shotsAfterReload;
        if (targetClip < 0)
        {
            targetClip = 0;
        }
        if (targetClip > maxClip)
        {
            targetClip = maxClip;
        }

        SetEntProp(weapon, Prop_Send, "m_iClip1", targetClip);

        if (g_bInfiniteMagazines)
        {
            g_iWeaponMags[weapon] = GetDefaultCS2MagCount(weapon);
        }
        else if (g_iWeaponMags[weapon] > 0)
        {
            // A completed reload consumes exactly one magazine, regardless of how
            // many placeholder rounds Source temporarily moved into the old clip.
            g_iWeaponMags[weapon]--;
        }

        ClearReloadTracking(weapon);
        ApplyPendingEntropyMagazineLoss(client, weapon);

        // If a second native reload was already queued at the boundary, stop only
        // that redundant reload state. IN_ATTACK is never intercepted or suppressed.
        if (HasEntProp(weapon, Prop_Data, "m_bInReload") &&
            view_as<bool>(GetEntProp(weapon, Prop_Data, "m_bInReload")))
        {
            SetEntProp(weapon, Prop_Data, "m_bInReload", 0);
        }

        if (updateReserve)
        {
            UpdateEngineAmmo(client, weapon);
        }
        return;
    }

    // No reserve was consumed and no ammo reached the clip. If the reload animation
    // ended or the player switched weapons, the transaction was cancelled; do not
    // charge a magazine.
    if (!bInReload || forceCancel)
    {
        ClearReloadTracking(weapon);
        ApplyPendingEntropyMagazineLoss(client, weapon);

        if (forceCancel && HasEntProp(weapon, Prop_Data, "m_bInReload") &&
            view_as<bool>(GetEntProp(weapon, Prop_Data, "m_bInReload")))
        {
            SetEntProp(weapon, Prop_Data, "m_bInReload", 0);
        }

        if (updateReserve)
        {
            UpdateEngineAmmo(client, weapon);
        }
    }
}

int GetWeaponReserveAmmo(int client, int weapon)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) ||
        weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon) ||
        !HasEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType") ||
        !HasEntProp(client, Prop_Send, "m_iAmmo"))
    {
        return -1;
    }

    int ammoType = GetEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType");
    int ammoArraySize = GetEntPropArraySize(client, Prop_Send, "m_iAmmo");
    if (ammoType < 0 || ammoArraySize <= 0 || ammoType >= ammoArraySize)
    {
        return -1;
    }

    return GetEntProp(client, Prop_Send, "m_iAmmo", _, ammoType);
}

void SetWeaponReserveAmmo(int client, int weapon, int amount)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) ||
        weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon) ||
        amount < 0 || !HasEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType") ||
        !HasEntProp(client, Prop_Send, "m_iAmmo"))
    {
        return;
    }

    int ammoType = GetEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType");
    int ammoArraySize = GetEntPropArraySize(client, Prop_Send, "m_iAmmo");
    if (ammoType < 0 || ammoArraySize <= 0 || ammoType >= ammoArraySize)
    {
        return;
    }

    int currentAmmo = GetEntProp(client, Prop_Send, "m_iAmmo", _, ammoType);
    if (currentAmmo != amount)
    {
        SetEntProp(client, Prop_Send, "m_iAmmo", amount, _, ammoType);
    }
}

void ClearReloadTracking(int weapon)
{
    if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES)
    {
        return;
    }

    g_bIsReloading[weapon] = false;
    g_iClipBeforeReload[weapon] = 0;
    g_iReloadEngineAmmoBefore[weapon] = -1;
}

void ClearClientReloadTracking(int client)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client))
    {
        return;
    }

    for (int slot = 0; slot <= 4; slot++)
    {
        int weapon = GetPlayerWeaponSlot(client, slot);
        if (weapon > 0 && weapon < MAX_WEAPON_ENTITIES && IsValidEntity(weapon))
        {
            if (g_bIsReloading[weapon] && HasEntProp(weapon, Prop_Data, "m_bInReload") &&
                view_as<bool>(GetEntProp(weapon, Prop_Data, "m_bInReload")))
            {
                SetEntProp(weapon, Prop_Data, "m_bInReload", 0);
            }
            ClearReloadTracking(weapon);
            ApplyPendingEntropyMagazineLoss(client, weapon);
        }
    }
}

void SetShotgunReserve(int client, int weapon)
{
    if (!g_bInfiniteMagazines || client <= 0 || client > MaxClients || !IsClientInGame(client) || weapon <= 0 || !IsValidEntity(weapon) ||
        !HasEntProp(client, Prop_Send, "m_hActiveWeapon") || GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon") != weapon)
    {
        return;
    }

    if (!HasEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType") || !HasEntProp(client, Prop_Send, "m_iAmmo"))
    {
        return;
    }

    int ammoType = GetEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType");
    if (ammoType < 0)
    {
        return;
    }

    int ammoArraySize = GetEntPropArraySize(client, Prop_Send, "m_iAmmo");
    if (ammoArraySize <= 0 || ammoType >= ammoArraySize)
    {
        return;
    }

    if (GetEntProp(client, Prop_Send, "m_iAmmo", _, ammoType) != SHOTGUN_RESERVE)
    {
        SetEntProp(client, Prop_Send, "m_iAmmo", SHOTGUN_RESERVE, _, ammoType);
    }
}

void UpdateEngineAmmo(int client, int weapon)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) ||
        weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon) ||
        g_bIsReloading[weapon] || !HasEntProp(client, Prop_Send, "m_hActiveWeapon") ||
        GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon") != weapon)
    {
        return;
    }

    if (!HasEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType") || !HasEntProp(client, Prop_Send, "m_iAmmo"))
    {
        return;
    }

    int ammoType = GetEntProp(weapon, Prop_Send, "m_iPrimaryAmmoType");
    if (ammoType < 0)
    {
        return;
    }

    int ammoArraySize = GetEntPropArraySize(client, Prop_Send, "m_iAmmo");
    if (ammoArraySize <= 0 || ammoType >= ammoArraySize)
    {
        return;
    }

    if (g_iWeaponMags[weapon] == -1 || (g_bInfiniteMagazines && g_iWeaponMags[weapon] <= 0))
    {
        g_iWeaponMags[weapon] = GetDefaultCS2MagCount(weapon);
    }

    // Avoid rewriting the same networked reserve value on every command tick.
    // This also reduces interference with the engine's reload transfer.
    SetWeaponReserveAmmo(client, weapon, g_iWeaponMags[weapon]);
}

public Action Timer_RefreshPlayerAmmo(Handle timer, any userid)
{
    int client = GetClientOfUserId(userid);

    if (client > 0 && IsClientInGame(client) && IsPlayerAlive(client))
    {
        EnforcePlayerWeaponsAmmo(client);
    }

    return Plugin_Handled;
}

void Frame_RefreshPlayerAmmo(any userid)
{
    int client = GetClientOfUserId(userid);

    if (client > 0 && IsClientInGame(client) && IsPlayerAlive(client))
    {
        EnforcePlayerWeaponsAmmo(client);
    }
}

void EnforcePlayerWeaponsAmmo(int client)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client))
    {
        return;
    }

    // Initialize the per-weapon magazine counters, but do not write every weapon's
    // ammo type in slot order. m_iAmmo is shared by ammo type in CS:S, so doing that
    // could briefly display the reserve from a non-active weapon.
    for (int slot = 0; slot <= 1; slot++)
    {
        int weapon = GetPlayerWeaponSlot(client, slot);
        if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon))
        {
            continue;
        }

        if (g_bInfiniteMagazines && IsShotgun(weapon))
        {
            SetShotgunReserve(client, weapon);
            continue;
        }

        if (GetWeaponMaxClip(weapon) != -1 &&
            (g_iWeaponMags[weapon] == -1 || (g_bInfiniteMagazines && g_iWeaponMags[weapon] <= 0)))
        {
            g_iWeaponMags[weapon] = GetDefaultCS2MagCount(weapon);
        }
    }

    int activeWeapon = GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon");
    if (activeWeapon > 0 && activeWeapon < MAX_WEAPON_ENTITIES && IsValidEntity(activeWeapon))
    {
        if (g_bInfiniteMagazines && IsShotgun(activeWeapon))
        {
            SetShotgunReserve(client, activeWeapon);
        }
        else if (GetWeaponMaxClip(activeWeapon) != -1)
        {
            UpdateEngineAmmo(client, activeWeapon);
        }
    }
}

bool IsShotgun(int weapon)
{
    if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon))
    {
        return false;
    }

    char classname[32];
    GetEdictClassname(weapon, classname, sizeof(classname));

    return StrEqual(classname, "weapon_m3", false) || StrEqual(classname, "weapon_xm1014", false);
}

int GetWeaponMaxClip(int weapon)
{
    if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon))
    {
        return -1;
    }

    char classname[32];
    GetEdictClassname(weapon, classname, sizeof(classname));

    if (StrEqual(classname, "weapon_usp")) return 12;
    if (StrEqual(classname, "weapon_glock")) return 20;
    if (StrEqual(classname, "weapon_deagle")) return 7;
    if (StrEqual(classname, "weapon_p228")) return 13;
    if (StrEqual(classname, "weapon_fiveseven")) return 20;
    if (StrEqual(classname, "weapon_elite")) return 30;

    if (StrEqual(classname, "weapon_mac10")) return 30;
    if (StrEqual(classname, "weapon_tmp")) return 30;
    if (StrEqual(classname, "weapon_mp5navy")) return 30;
    if (StrEqual(classname, "weapon_ump45")) return 25;
    if (StrEqual(classname, "weapon_p90")) return 50;

    if (StrEqual(classname, "weapon_ak47")) return 30;
    if (StrEqual(classname, "weapon_m4a1")) return 30;
    if (StrEqual(classname, "weapon_galil")) return 35;
    if (StrEqual(classname, "weapon_famas")) return 25;
    if (StrEqual(classname, "weapon_aug")) return 30;
    if (StrEqual(classname, "weapon_sg552")) return 30;

    if (StrEqual(classname, "weapon_scout")) return 10;
    if (StrEqual(classname, "weapon_awp")) return 5;
    if (StrEqual(classname, "weapon_g3sg1")) return 20;
    if (StrEqual(classname, "weapon_sg550")) return 20;

    if (StrEqual(classname, "weapon_m249")) return 100;

    return -1;
}

int GetDefaultCS2MagCount(int weapon)
{
    if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon))
    {
        return -1;
    }

    char classname[32];
    GetEdictClassname(weapon, classname, sizeof(classname));

    if (StrEqual(classname, "weapon_usp")) return 2;
    if (StrEqual(classname, "weapon_glock")) return 3;
    if (StrEqual(classname, "weapon_deagle")) return 3;
    if (StrEqual(classname, "weapon_p228")) return 3;
    if (StrEqual(classname, "weapon_fiveseven")) return 2;
    if (StrEqual(classname, "weapon_elite")) return 2;

    if (StrEqual(classname, "weapon_mac10")) return 3;
    if (StrEqual(classname, "weapon_tmp")) return 2;
    if (StrEqual(classname, "weapon_mp5navy")) return 3;
    if (StrEqual(classname, "weapon_ump45")) return 3;
    if (StrEqual(classname, "weapon_p90")) return 2;

    if (StrEqual(classname, "weapon_ak47")) return 3;
    if (StrEqual(classname, "weapon_m4a1")) return 4;
    if (StrEqual(classname, "weapon_galil")) return 4;
    if (StrEqual(classname, "weapon_famas")) return 4;
    if (StrEqual(classname, "weapon_aug")) return 3;
    if (StrEqual(classname, "weapon_sg552")) return 3;

    if (StrEqual(classname, "weapon_scout")) return 2;
    if (StrEqual(classname, "weapon_awp")) return 2;
    if (StrEqual(classname, "weapon_g3sg1")) return 2;
    if (StrEqual(classname, "weapon_sg550")) return 2;

    if (StrEqual(classname, "weapon_m249")) return 2;

    return -1;
}

void ResetAllWeaponStates()
{
    for (int i = 0; i < MAX_WEAPON_ENTITIES; i++)
    {
        g_iWeaponMags[i] = -1;
        g_iEntropyPendingMagazineLoss[i] = 0;
        ClearReloadTracking(i);
    }
}

void ApplyPendingEntropyMagazineLoss(int client, int weapon)
{
    if (weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon))
    {
        return;
    }
    int pending = g_iEntropyPendingMagazineLoss[weapon];
    if (pending <= 0)
    {
        return;
    }
    g_iEntropyPendingMagazineLoss[weapon] = 0;

    // Infinite-magazine mode replenishes the authoritative reserve by design.
    if (g_bInfiniteMagazines)
    {
        return;
    }
    if (g_iWeaponMags[weapon] < 0)
    {
        g_iWeaponMags[weapon] = GetDefaultCS2MagCount(weapon);
    }
    g_iWeaponMags[weapon] -= pending;
    if (g_iWeaponMags[weapon] < 0)
    {
        g_iWeaponMags[weapon] = 0;
    }
    if (client > 0 && client <= MaxClients && IsClientInGame(client))
    {
        UpdateEngineAmmo(client, weapon);
    }
}

public any Native_RemoveReserveMagazines(Handle plugin, int numParams)
{
    int client = GetNativeCell(1);
    int weapon = GetNativeCell(2);
    int amount = GetNativeCell(3);
    if (client < 1 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client) ||
        amount <= 0 || weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon) ||
        !HasEntProp(client, Prop_Send, "m_hActiveWeapon") ||
        GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon") != weapon ||
        GetWeaponMaxClip(weapon) <= 0 || g_bInfiniteMagazines)
    {
        return false;
    }

    if (g_iWeaponMags[weapon] < 0)
    {
        g_iWeaponMags[weapon] = GetDefaultCS2MagCount(weapon);
    }
    int available = g_iWeaponMags[weapon] - g_iEntropyPendingMagazineLoss[weapon];
    if (available <= 0)
    {
        return false;
    }
    if (amount > available)
    {
        amount = available;
    }

    if (g_bIsReloading[weapon])
    {
        // Resolve the current reload first, then remove the requested reserve magazines.
        // This avoids editing the temporary m_iAmmo value that Source transfers into the clip.
        g_iEntropyPendingMagazineLoss[weapon] += amount;
        return true;
    }

    g_iWeaponMags[weapon] -= amount;
    if (g_iWeaponMags[weapon] < 0)
    {
        g_iWeaponMags[weapon] = 0;
    }
    UpdateEngineAmmo(client, weapon);
    return true;
}

public any Native_RemoveOwnedWeaponReserveMagazines(Handle plugin, int numParams)
{
    int client = GetNativeCell(1);
    int weapon = GetNativeCell(2);
    int amount = GetNativeCell(3);

    if (client < 1 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client) ||
        amount <= 0 || weapon <= 0 || weapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(weapon) ||
        !HasEntProp(client, Prop_Send, "m_hMyWeapons") || GetWeaponMaxClip(weapon) <= 0 ||
        g_bInfiniteMagazines)
    {
        return false;
    }

    // Emptyer may target a player who is holding a knife, grenade or C4. Validate
    // that the requested firearm belongs to the player, without requiring it to be active.
    bool ownsWeapon = false;
    int inventorySize = GetEntPropArraySize(client, Prop_Send, "m_hMyWeapons");
    for (int index = 0; index < inventorySize; index++)
    {
        if (GetEntPropEnt(client, Prop_Send, "m_hMyWeapons", index) == weapon)
        {
            ownsWeapon = true;
            break;
        }
    }
    if (!ownsWeapon)
    {
        return false;
    }

    if (g_iWeaponMags[weapon] < 0)
    {
        g_iWeaponMags[weapon] = GetDefaultCS2MagCount(weapon);
    }
    int available = g_iWeaponMags[weapon] - g_iEntropyPendingMagazineLoss[weapon];
    if (available <= 0)
    {
        return false;
    }
    if (amount > available)
    {
        amount = available;
    }

    if (g_bIsReloading[weapon])
    {
        // Resolve the reload first, then apply the requested magazine loss.
        // This avoids editing the shared engine ammo array during a reload transfer.
        g_iEntropyPendingMagazineLoss[weapon] += amount;
        return true;
    }

    g_iWeaponMags[weapon] -= amount;
    if (g_iWeaponMags[weapon] < 0)
    {
        g_iWeaponMags[weapon] = 0;
    }

    // m_iAmmo is shared by ammo type in CS:S. Writing the reserve for an inactive
    // firearm could overwrite the currently held gun's displayed reserve. Its
    // authoritative per-weapon count is already updated and will sync on weapon switch.
    if (HasEntProp(client, Prop_Send, "m_hActiveWeapon") &&
        GetEntPropEnt(client, Prop_Send, "m_hActiveWeapon") == weapon)
    {
        UpdateEngineAmmo(client, weapon);
    }
    return true;
}

public any Native_TransferReserveMagazines(Handle plugin, int numParams)
{
    int sourceClient = GetNativeCell(1);
    int sourceWeapon = GetNativeCell(2);
    int destinationClient = GetNativeCell(3);
    int destinationWeapon = GetNativeCell(4);
    int requestedAmount = GetNativeCell(5); // 0 means transfer the entire available reserve.

    if (sourceClient < 1 || sourceClient > MaxClients || destinationClient < 1 || destinationClient > MaxClients ||
        sourceClient == destinationClient || requestedAmount < 0 || !IsClientInGame(sourceClient) || !IsClientInGame(destinationClient) ||
        !IsPlayerAlive(sourceClient) || !IsPlayerAlive(destinationClient) ||
        sourceWeapon <= 0 || sourceWeapon >= MAX_WEAPON_ENTITIES || destinationWeapon <= 0 ||
        destinationWeapon >= MAX_WEAPON_ENTITIES || !IsValidEntity(sourceWeapon) || !IsValidEntity(destinationWeapon) ||
        !HasEntProp(sourceClient, Prop_Send, "m_hActiveWeapon") ||
        !HasEntProp(destinationClient, Prop_Send, "m_hActiveWeapon") ||
        GetEntPropEnt(sourceClient, Prop_Send, "m_hActiveWeapon") != sourceWeapon ||
        GetEntPropEnt(destinationClient, Prop_Send, "m_hActiveWeapon") != destinationWeapon ||
        GetWeaponMaxClip(sourceWeapon) <= 0 || GetWeaponMaxClip(destinationWeapon) <= 0 || g_bInfiniteMagazines)
    {
        return 0;
    }

    // Never alter reserve counts while either weapon participates in the native reload
    // transaction. The caller can try another candidate or wait for the next activation.
    bool sourceEngineReloading = HasEntProp(sourceWeapon, Prop_Data, "m_bInReload") &&
        view_as<bool>(GetEntProp(sourceWeapon, Prop_Data, "m_bInReload"));
    bool destinationEngineReloading = HasEntProp(destinationWeapon, Prop_Data, "m_bInReload") &&
        view_as<bool>(GetEntProp(destinationWeapon, Prop_Data, "m_bInReload"));
    if (g_bIsReloading[sourceWeapon] || g_bIsReloading[destinationWeapon] ||
        sourceEngineReloading || destinationEngineReloading)
    {
        return 0;
    }

    if (g_iWeaponMags[sourceWeapon] < 0)
    {
        g_iWeaponMags[sourceWeapon] = GetDefaultCS2MagCount(sourceWeapon);
    }
    if (g_iWeaponMags[destinationWeapon] < 0)
    {
        g_iWeaponMags[destinationWeapon] = GetDefaultCS2MagCount(destinationWeapon);
    }

    int available = g_iWeaponMags[sourceWeapon] - g_iEntropyPendingMagazineLoss[sourceWeapon];
    if (available <= 0)
    {
        return 0;
    }

    int amount = requestedAmount == 0 ? available : requestedAmount;
    if (amount > available) amount = available;
    if (amount <= 0) return 0;

    g_iWeaponMags[sourceWeapon] -= amount;
    if (g_iWeaponMags[sourceWeapon] < 0) g_iWeaponMags[sourceWeapon] = 0;
    g_iWeaponMags[destinationWeapon] += amount;

    UpdateEngineAmmo(sourceClient, sourceWeapon);
    UpdateEngineAmmo(destinationClient, destinationWeapon);
    return amount;
}

public any Native_SetInfiniteMode(Handle plugin, int numParams)
{
    g_bInfiniteMagazines = GetNativeCell(1) != 0;

    if (g_bInfiniteMagazines)
    {
        for (int client = 1; client <= MaxClients; client++)
        {
            if (IsClientInGame(client) && IsPlayerAlive(client))
            {
                EnforcePlayerWeaponsAmmo(client);
            }
        }
    }

    return 0;
}

// Isolated grenade refill path. The magazine/reload code above is intentionally unchanged.
public void Event_GrenadePlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client > 0 && client <= MaxClients)
    {
        g_iGrenadeLifeSerial[client]++;
    }
}

public void Event_GrenadeRoundStart(Event event, const char[] name, bool dontBroadcast)
{
    // Invalidate delayed refills from the previous round.
    for (int client = 1; client <= MaxClients; client++)
    {
        g_iGrenadeLifeSerial[client]++;
    }
}

public void Event_GrenadeWeaponFire(Event event, const char[] name, bool dontBroadcast)
{
    // GunGame already owns its HE refill path while its infinite mode is active.
    if (g_bInfiniteMagazines || !IsInfiniteAmmoEnabled())
    {
        return;
    }

    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client))
    {
        return;
    }

    char weaponName[32];
    event.GetString("weapon", weaponName, sizeof(weaponName));
    int grenadeType = GetInfiniteGrenadeType(weaponName);
    if (grenadeType == GRENADE_TYPE_NONE)
    {
        return;
    }

    ScheduleInfiniteGrenadeRefill(client, grenadeType);
}

public void Event_GrenadeHEDetonate(Event event, const char[] name, bool dontBroadcast)
{
    // Fallback for CS:S builds that do not report weapon_fire for an HE throw.
    if (g_bInfiniteMagazines || !IsInfiniteAmmoEnabled())
    {
        return;
    }

    int client = GetClientOfUserId(event.GetInt("userid"));
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client))
    {
        return;
    }

    ScheduleInfiniteGrenadeRefill(client, GRENADE_TYPE_HE);
}

void ScheduleInfiniteGrenadeRefill(int client, int grenadeType)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client) ||
        grenadeType == GRENADE_TYPE_NONE)
    {
        return;
    }

    DataPack pack = null;
    Handle timer = CreateDataTimer(GRENADE_REFILL_DELAY, Timer_RefillInfiniteGrenade, pack, TIMER_FLAG_NO_MAPCHANGE);
    if (timer == null)
    {
        // CreateDataTimer allocates the DataPack before creating the timer.
        // If timer creation fails, no timer owns the pack, so release it here.
        if (pack != null)
        {
            delete pack;
        }
        return;
    }

    if (pack == null)
    {
        // Defensive fallback: never leave a timer running without its expected payload.
        KillTimer(timer);
        return;
    }

    pack.WriteCell(GetClientUserId(client));
    pack.WriteCell(grenadeType);
    pack.WriteCell(g_iGrenadeLifeSerial[client]);
}

public Action Timer_RefillInfiniteGrenade(Handle timer, DataPack pack)
{
    pack.Reset();
    int userid = pack.ReadCell();
    int grenadeType = pack.ReadCell();
    int lifeSerial = pack.ReadCell();

    int client = GetClientOfUserId(userid);
    if (g_bInfiniteMagazines || !IsInfiniteAmmoEnabled() ||
        client <= 0 || client > MaxClients || !IsClientInGame(client) || !IsPlayerAlive(client) ||
        g_iGrenadeLifeSerial[client] != lifeSerial)
    {
        return Plugin_Stop;
    }

    char classname[32];
    GetInfiniteGrenadeClassname(grenadeType, classname, sizeof(classname));
    int ammoType = GetInfiniteGrenadeAmmoType(grenadeType);
    if (classname[0] == '\0' || ammoType < 0)
    {
        return Plugin_Stop;
    }

    // Refill only when the current grenade pool is empty. Multiple throw events
    // therefore cannot award duplicate replacements for the same depleted pool.
    int currentAmmo = GetClientGrenadeAmmo(client, ammoType);
    if (currentAmmo < 0 || currentAmmo > 0)
    {
        return Plugin_Stop;
    }

    // CS:S may retain an empty grenade weapon entity after its final charge.
    int oldGrenade = FindClientGrenade(client, classname);
    if (oldGrenade > MaxClients && IsValidEntity(oldGrenade))
    {
        RemovePlayerItem(client, oldGrenade);
        if (IsValidEntity(oldGrenade))
        {
            RemoveEntity(oldGrenade);
        }
    }

    int newGrenade = GivePlayerItem(client, classname);
    if (newGrenade > MaxClients && IsValidEntity(newGrenade))
    {
        SetIssuedGrenadeAmmo(client, newGrenade, 1);
    }

    return Plugin_Stop;
}

bool IsInfiniteAmmoEnabled()
{
    if (g_cvInfiniteAmmo == null)
    {
        g_cvInfiniteAmmo = FindConVar("sv_infinite_ammo");
    }

    if (g_cvInfiniteAmmo == null)
    {
        return false;
    }

    int mode = g_cvInfiniteAmmo.IntValue;
    return mode == 1 || mode == 2;
}

int GetInfiniteGrenadeType(const char[] weaponName)
{
    if (StrEqual(weaponName, "hegrenade", false) || StrEqual(weaponName, "weapon_hegrenade", false))
    {
        return GRENADE_TYPE_HE;
    }
    if (StrEqual(weaponName, "flashbang", false) || StrEqual(weaponName, "weapon_flashbang", false))
    {
        return GRENADE_TYPE_FLASH;
    }
    if (StrEqual(weaponName, "smokegrenade", false) || StrEqual(weaponName, "weapon_smokegrenade", false))
    {
        return GRENADE_TYPE_SMOKE;
    }
    return GRENADE_TYPE_NONE;
}

void GetInfiniteGrenadeClassname(int grenadeType, char[] classname, int maxlen)
{
    if (grenadeType == GRENADE_TYPE_HE)
    {
        strcopy(classname, maxlen, "weapon_hegrenade");
    }
    else if (grenadeType == GRENADE_TYPE_FLASH)
    {
        strcopy(classname, maxlen, "weapon_flashbang");
    }
    else if (grenadeType == GRENADE_TYPE_SMOKE)
    {
        strcopy(classname, maxlen, "weapon_smokegrenade");
    }
    else
    {
        classname[0] = '\0';
    }
}

int GetInfiniteGrenadeAmmoType(int grenadeType)
{
    switch (grenadeType)
    {
        case GRENADE_TYPE_HE: return HEGRENADE_AMMO;
        case GRENADE_TYPE_FLASH: return FLASHBANG_AMMO;
        case GRENADE_TYPE_SMOKE: return SMOKEGRENADE_AMMO;
    }
    return -1;
}

int GetClientGrenadeAmmo(int client, int ammoType)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) ||
        ammoType < 0 || !HasEntProp(client, Prop_Send, "m_iAmmo"))
    {
        return -1;
    }

    int ammoArraySize = GetEntPropArraySize(client, Prop_Send, "m_iAmmo");
    if (ammoArraySize <= 0 || ammoType >= ammoArraySize)
    {
        return -1;
    }

    return GetEntProp(client, Prop_Send, "m_iAmmo", 4, ammoType);
}

void SetIssuedGrenadeAmmo(int client, int grenade, int amount)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client) ||
        grenade <= MaxClients || !IsValidEntity(grenade) || amount < 1 ||
        !HasEntProp(grenade, Prop_Send, "m_iPrimaryAmmoType") ||
        !HasEntProp(client, Prop_Send, "m_iAmmo"))
    {
        return;
    }

    int ammoType = GetEntProp(grenade, Prop_Send, "m_iPrimaryAmmoType");
    int ammoArraySize = GetEntPropArraySize(client, Prop_Send, "m_iAmmo");
    if (ammoType < 0 || ammoArraySize <= 0 || ammoType >= ammoArraySize)
    {
        return;
    }

    SetEntProp(client, Prop_Send, "m_iAmmo", amount, 4, ammoType);
}

int FindClientGrenade(int client, const char[] desiredClassname)
{
    if (client <= 0 || client > MaxClients || !IsClientInGame(client))
    {
        return -1;
    }

    for (int slot = 0; slot <= 4; slot++)
    {
        int weapon = GetPlayerWeaponSlot(client, slot);
        if (weapon <= MaxClients || !IsValidEntity(weapon))
        {
            continue;
        }

        char classname[32];
        GetEdictClassname(weapon, classname, sizeof(classname));
        if (StrEqual(classname, desiredClassname, false))
        {
            return weapon;
        }
    }

    return -1;
}


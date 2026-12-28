#include <sourcemod>
#include <sdktools>
#include <cstrike>

#pragma semicolon 1
#pragma newdecls required

#define PLUGIN_VERSION "3.1"

ConVar g_hCvEnabled;

public Plugin myinfo = 
{
	name = "CS:S DeadChat Visibility",
	author = "PaK",
	description = "Allows alive players to see messages from dead players and spectators (respects team-say)",
	version = PLUGIN_VERSION,
	url = ""
};

public void OnPluginStart()
{
	if (GetEngineVersion() != Engine_CSS)
	{
		SetFailState("This plugin is designed for Counter-Strike: Source only.");
	}

	if (GetUserMessageId("SayText2") == INVALID_MESSAGE_ID)
	{
		SetFailState("Counter-Strike: Source SayText2 usermessage is unavailable.");
	}

	CreateConVar("sm_deadchat_version", PLUGIN_VERSION, "CS:S DeadChat Relay Version", FCVAR_NOTIFY | FCVAR_DONTRECORD);
	g_hCvEnabled = CreateConVar("sm_deadchat_enabled", "1", "1 = Wlaczony relay czatu, 0 = Wylaczony", _, true, 0.0, true, 1.0);

	// Przechwytujemy komendy czatu przed silnikiem gry
	AddCommandListener(Command_Say, "say");
	AddCommandListener(Command_SayTeam, "say_team");
}

public Action Command_Say(int client, const char[] command, int argc)
{
	if (!g_hCvEnabled.BoolValue)
		return Plugin_Continue;

	// Ignoruj konsolę serwera i niepołączonych graczy
	if (client <= 0 || !IsClientInGame(client))
		return Plugin_Continue;

	// Jeśli gracz ŻYJE, pozwalamy silnikowi CS:S obsłużyć czat normalnie
	if (IsPlayerAlive(client))
		return Plugin_Continue;

	// Pobieramy treść wiadomości
	char text[128];
	GetCmdArgString(text, sizeof(text));
	StripQuotes(text);

	// Ignorujemy puste wiadomości
	if (text[0] == '\0')
		return Plugin_Handled;

	// Wykonujemy własne rozesłanie wiadomości dla czatu ogólnego (say)
	ProcessDeadChat(client, text, false);

	// Blokujemy domyślne przetwarzanie silnika, aby zapobiec podwójnym wiadomościom
	return Plugin_Handled;
}

public Action Command_SayTeam(int client, const char[] command, int argc)
{
	if (!g_hCvEnabled.BoolValue)
		return Plugin_Continue;

	if (client <= 0 || !IsClientInGame(client))
		return Plugin_Continue;

	// Jeśli gracz ŻYJE, pozwalamy silnikowi CS:S obsłużyć czat drużynowy normalnie
	if (IsPlayerAlive(client))
		return Plugin_Continue;

	char text[128];
	GetCmdArgString(text, sizeof(text));
	StripQuotes(text);

	if (text[0] == '\0')
		return Plugin_Handled;

	// Wykonujemy własne rozesłanie wiadomości dla czatu drużynowego (say_team)
	ProcessDeadChat(client, text, true);

	return Plugin_Handled;
}

void ProcessDeadChat(int sender, const char[] text, bool isTeamOnly)
{
	int senderTeam = GetClientTeam(sender);
	char clientName[32];
	GetClientName(sender, clientName, sizeof(clientName));

	char msgType[32];

	if (!isTeamOnly)
	{
		// --- CZAT OGÓLNY (SAY) ---
		if (senderTeam == CS_TEAM_SPECTATOR)
		{
			Format(msgType, sizeof(msgType), "Cstrike_Chat_AllSpec");
		}
		else
		{
			Format(msgType, sizeof(msgType), "Cstrike_Chat_AllDead");
		}

		// Wysyłamy do WSZYSTKICH graczy na serwerze (zarówno żywych, jak i martwych)
		for (int i = 1; i <= MaxClients; i++)
		{
			if (IsClientInGame(i) && !IsFakeClient(i))
			{
				SendSayText2(i, sender, msgType, clientName, text);
			}
		}
	}
	else
	{
		// --- CZAT DRUŻYNOWY (SAY_TEAM) ---
		if (senderTeam == CS_TEAM_T)
		{
			Format(msgType, sizeof(msgType), "Cstrike_Chat_T_Dead");
		}
		else if (senderTeam == CS_TEAM_CT)
		{
			Format(msgType, sizeof(msgType), "Cstrike_Chat_CT_Dead");
		}
		else if (senderTeam == CS_TEAM_SPECTATOR)
		{
			Format(msgType, sizeof(msgType), "Cstrike_Chat_Spec");
		}
		else
		{
			return;
		}

		// Wysyłamy TYLKO do członków TEJ SAMEJ drużyny (żywe i martwe osoby z zespołu)
		for (int i = 1; i <= MaxClients; i++)
		{
			if (IsClientInGame(i) && !IsFakeClient(i) && GetClientTeam(i) == senderTeam)
			{
				SendSayText2(i, sender, msgType, clientName, text);
			}
		}
	}
}

void SendSayText2(int recipient, int sender, const char[] msgType, const char[] name, const char[] message)
{
	Handle hBmsg = StartMessageOne("SayText2", recipient, USERMSG_RELIABLE);
	if (hBmsg != INVALID_HANDLE)
	{
		BfWriteByte(hBmsg, sender);
		BfWriteByte(hBmsg, true); // Parametr określający wiadomość czatu
		BfWriteString(hBmsg, msgType);
		BfWriteString(hBmsg, name);
		BfWriteString(hBmsg, message);
		EndMessage();
	}
}
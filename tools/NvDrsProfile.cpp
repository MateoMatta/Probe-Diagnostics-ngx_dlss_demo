// E1.5 helper: temporary per-application NVIDIA driver profile for diagnostic experiments.
// Build (x64 VS prompt): cl /nologo /EHsc /O2 /I<ROOT>\external\nvapi NvDrsProfile.cpp /Fe:NvDrsProfile.exe /link <ROOT>\external\nvapi\amd64\nvapi64.lib
// Commands (all use the setting PS_TEXFILTER_DISABLE_TRILIN_SLOPE unless a numeric id is given as last argument):
//   NvDrsProfile get-global [settingIdHex]            value of the setting in the base profile (or SETTING_NOT_FOUND)
//   NvDrsProfile get-app <exe> [settingIdHex]         profile that owns <exe> and the setting value there
//   NvDrsProfile create <profile> <exe> <value> [settingIdHex]   create user profile, add <exe>, set value, save
//   NvDrsProfile delete <profile>                     delete user profile, save
//   NvDrsProfile save-file <path>                     NvAPI_DRS_SaveSettingsToFile (full database snapshot)
//   NvDrsProfile count                                number of profiles
//   NvDrsProfile dump [file]                          logical dump (profiles, apps, settings) of the live database, or of a saved
//                                                     snapshot loaded into this session only (never saved back)
#include <windows.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include "nvapi.h"
#include "NvApiDriverSettings.h"

static void copyW(NvAPI_UnicodeString dst, const wchar_t* src) { wcsncpy_s(reinterpret_cast<wchar_t*>(dst), NVAPI_UNICODE_STRING_MAX, src, _TRUNCATE); }

static int fail(const char* what, NvAPI_Status s) { char msg[256] = {}; NvAPI_GetErrorMessage(s, msg); printf("ERROR %s status=%d %s\n", what, (int)s, msg); return 2; }

static int printSetting(NvDRSSessionHandle h, NvDRSProfileHandle p, NvU32 id, const char* tag)
{
    NVDRS_SETTING s = {}; s.version = NVDRS_SETTING_VER;
    NvAPI_Status st = NvAPI_DRS_GetSetting(h, p, id, &s);
    if (st == NVAPI_SETTING_NOT_FOUND) { printf("%s setting=0x%08X SETTING_NOT_FOUND\n", tag, id); return 0; }
    if (st != NVAPI_OK) return fail("GetSetting", st);
    printf("%s setting=0x%08X value=%u location=%d predefined=%d\n", tag, id, s.u32CurrentValue, (int)s.settingLocation, (int)s.isCurrentPredefined);
    return 0;
}

static void dumpAll(NvDRSSessionHandle h)
{
    NvU32 n = 0; NvAPI_DRS_GetNumProfiles(h, &n);
    for (NvU32 i = 0; i < n; ++i)
    {
        NvDRSProfileHandle p = nullptr;
        if (NvAPI_DRS_EnumProfiles(h, i, &p) != NVAPI_OK) { printf("ENUM_FAIL %u\n", i); continue; }
        NVDRS_PROFILE info = {}; info.version = NVDRS_PROFILE_VER; NvAPI_DRS_GetProfileInfo(h, p, &info);
        printf("P %ls apps=%u settings=%u predef=%u\n", reinterpret_cast<wchar_t*>(info.profileName), info.numOfApps, info.numOfSettings, info.isPredefined);
        for (NvU32 a = 0; a < info.numOfApps; )
        {
            NVDRS_APPLICATION apps[16]; NvU32 cnt = 16;
            for (auto& x : apps) { x = {}; x.version = NVDRS_APPLICATION_VER; }
            NvAPI_Status st = NvAPI_DRS_EnumApplications(h, p, a, &cnt, apps);
            if (st != NVAPI_OK && st != NVAPI_END_ENUMERATION) break;
            if (cnt == 0) break;
            for (NvU32 k = 0; k < cnt; ++k) printf("  A %ls\n", reinterpret_cast<wchar_t*>(apps[k].appName));
            a += cnt;
        }
        for (NvU32 sidx = 0; sidx < info.numOfSettings; )
        {
            static NVDRS_SETTING sets[32]; NvU32 cnt = 32;
            for (auto& x : sets) { x = {}; x.version = NVDRS_SETTING_VER; }
            NvAPI_Status st = NvAPI_DRS_EnumSettings(h, p, sidx, &cnt, sets);
            if (st != NVAPI_OK && st != NVAPI_END_ENUMERATION) break;
            if (cnt == 0) break;
            for (NvU32 k = 0; k < cnt; ++k)
                printf("  S 0x%08X type=%d loc=%d u32=%u\n", sets[k].settingId, (int)sets[k].settingType, (int)sets[k].settingLocation,
                       sets[k].settingType == NVDRS_DWORD_TYPE ? sets[k].u32CurrentValue : 0u);
            sidx += cnt;
        }
    }
}

int wmain(int argc, wchar_t** argv)
{
    if (argc < 2) { printf("usage: see source header\n"); return 1; }
    std::wstring cmd = argv[1];
    NvAPI_Status st = NvAPI_Initialize();
    if (st != NVAPI_OK) return fail("Initialize", st);
    NvDRSSessionHandle h = nullptr;
    st = NvAPI_DRS_CreateSession(&h); if (st != NVAPI_OK) return fail("CreateSession", st);
    st = NvAPI_DRS_LoadSettings(h); if (st != NVAPI_OK) return fail("LoadSettings", st);
    int rc = 0;
    auto idArg = [&](int i) -> NvU32 { return (argc > i) ? (NvU32)wcstoul(argv[i], nullptr, 16) : (NvU32)PS_TEXFILTER_DISABLE_TRILIN_SLOPE_ID; };
    if (cmd == L"get-global")
    {
        NvDRSProfileHandle base = nullptr;
        if ((st = NvAPI_DRS_GetBaseProfile(h, &base)) != NVAPI_OK) rc = fail("GetBaseProfile", st);
        else rc = printSetting(h, base, idArg(2), "global_base");
        NvDRSProfileHandle cur = nullptr;
        if (rc == 0 && (st = NvAPI_DRS_GetCurrentGlobalProfile(h, &cur)) == NVAPI_OK) rc = printSetting(h, cur, idArg(2), "global_current");
    }
    else if (cmd == L"get-app" && argc >= 3)
    {
        NvDRSProfileHandle p = nullptr; NVDRS_APPLICATION app = {}; app.version = NVDRS_APPLICATION_VER;
        NvAPI_UnicodeString name = {}; copyW(name, argv[2]);
        st = NvAPI_DRS_FindApplicationByName(h, name, &p, &app);
        if (st == NVAPI_EXECUTABLE_NOT_FOUND) printf("app=%ls NO_PROFILE\n", argv[2]);
        else if (st != NVAPI_OK) rc = fail("FindApplicationByName", st);
        else
        {
            NVDRS_PROFILE info = {}; info.version = NVDRS_PROFILE_VER; NvAPI_DRS_GetProfileInfo(h, p, &info);
            printf("app=%ls profile=%ls predefined=%u\n", argv[2], reinterpret_cast<wchar_t*>(info.profileName), info.isPredefined);
            rc = printSetting(h, p, idArg(3), "app_profile");
        }
    }
    else if (cmd == L"create" && argc >= 5)
    {
        NVDRS_PROFILE prof = {}; prof.version = NVDRS_PROFILE_VER; copyW(prof.profileName, argv[2]);
        NvDRSProfileHandle p = nullptr;
        if ((st = NvAPI_DRS_CreateProfile(h, &prof, &p)) != NVAPI_OK) rc = fail("CreateProfile", st);
        else
        {
            NVDRS_APPLICATION app = {}; app.version = NVDRS_APPLICATION_VER; copyW(app.appName, argv[3]); copyW(app.userFriendlyName, argv[3]);
            if ((st = NvAPI_DRS_CreateApplication(h, p, &app)) != NVAPI_OK) rc = fail("CreateApplication", st);
            else
            {
                NVDRS_SETTING s = {}; s.version = NVDRS_SETTING_VER; s.settingId = idArg(5); s.settingType = NVDRS_DWORD_TYPE;
                s.settingLocation = NVDRS_CURRENT_PROFILE_LOCATION; s.u32CurrentValue = (NvU32)wcstoul(argv[4], nullptr, 10);
                if ((st = NvAPI_DRS_SetSetting(h, p, &s)) != NVAPI_OK) rc = fail("SetSetting", st);
                else if ((st = NvAPI_DRS_SaveSettings(h)) != NVAPI_OK) rc = fail("SaveSettings", st);
                else { printf("created profile=%ls app=%ls value=%ls\n", argv[2], argv[3], argv[4]); rc = printSetting(h, p, idArg(5), "readback"); }
            }
        }
    }
    else if (cmd == L"delete" && argc >= 3)
    {
        NvAPI_UnicodeString name = {}; copyW(name, argv[2]);
        NvDRSProfileHandle p = nullptr;
        if ((st = NvAPI_DRS_FindProfileByName(h, name, &p)) == NVAPI_PROFILE_NOT_FOUND) printf("profile=%ls NOT_FOUND\n", argv[2]);
        else if (st != NVAPI_OK) rc = fail("FindProfileByName", st);
        else if ((st = NvAPI_DRS_DeleteProfile(h, p)) != NVAPI_OK) rc = fail("DeleteProfile", st);
        else if ((st = NvAPI_DRS_SaveSettings(h)) != NVAPI_OK) rc = fail("SaveSettings", st);
        else printf("deleted profile=%ls\n", argv[2]);
    }
    else if (cmd == L"save-file" && argc >= 3)
    {
        NvAPI_UnicodeString path = {}; copyW(path, argv[2]);
        if ((st = NvAPI_DRS_SaveSettingsToFile(h, path)) != NVAPI_OK) rc = fail("SaveSettingsToFile", st); else printf("saved %ls\n", argv[2]);
    }
    else if (cmd == L"dump")
    {
        if (argc >= 3)
        {
            NvAPI_UnicodeString path = {}; copyW(path, argv[2]);
            if ((st = NvAPI_DRS_LoadSettingsFromFile(h, path)) != NVAPI_OK) { rc = fail("LoadSettingsFromFile", st); }
        }
        if (rc == 0) dumpAll(h);
    }
    else if (cmd == L"count")
    {
        NvU32 n = 0; NvAPI_DRS_GetNumProfiles(h, &n); printf("profiles=%u\n", n);
    }
    else { printf("unknown command\n"); rc = 1; }
    NvAPI_DRS_DestroySession(h);
    return rc;
}

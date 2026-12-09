// ============================================================================
// QWTF Live - Standalone Race Mode
// ============================================================================
// Features:
// - Single active racer at a time, auto-assigned to Blue team (team_no = 1)
// - Everyone else waits in an automatic FIFO spectator queue until their turn
// - Deterministic Blue spawn selection (always uses the exact same Blue spawn)
// - Class selection allowed before countdown starts (defaults to Soldier)
// - 15-second ready timer upon joining Blue team; moves player to back of queue
//   if 'race' is not typed within 15 seconds
// - 'race' starts a 3-second countdown in spawn with movement/weapons frozen
// - High-precision timer starts in spawn at the end of countdown and stops on
//   flag capture (with flag pickup split tracking)
// - 90-second maximum run time limit (automatically ends run failed at 90s)
// - 'unrace' abandons the current run at any time
// - Built-in Top 10 leaderboard persistence per map + JSON/Webhook export
// ============================================================================

#define MAX_RACE_RECORDS 10
#define RACE_MAX_RUN_TIME 90.0
#define RACE_ARMED_GRACE_TIME 5.0
#define MAX_CACHED_GOALS 32
#define MAX_CACHED_BREAKABLES 64

struct RaceRecord {
    float rec_time;
    float rec_split;
    string racer;
    float playerclass;
    string date;
};

static RaceRecord map_records[MAX_RACE_RECORDS];
static float num_map_records;
static float race_records_loaded;
static string race_loaded_map;
static float race_loaded_submode;

static entity race_cached_goals[MAX_CACHED_GOALS];
static float num_race_cached_goals;
static entity race_cached_breakables[MAX_CACHED_BREAKABLES];
static float num_race_cached_breakables;
static float race_map_ents_cached;

static entity race_active_players[32];
static float num_race_active_players;
static float race_waiting_count;

static string race_last_server_status;

static entity race_ev_ent;
static vector race_ev_bmin;
static vector race_ev_bmax;
static float race_ev_grow;

static float (vector from, vector to, vector pmins, vector pmaxs, vector bmin, vector bmax, float grow) Race_SweepFraction = {
    vector lo = bmin - pmaxs - [grow, grow, grow];
    vector hi = bmax - pmins + [grow, grow, grow];
    vector d = to - from;
    float tmin = -1000000000;
    float tmax = 1000000000;

    for (float a = 0; a < 3; a++) {
        float p = from[a];
        float dd = d[a];
        float l = lo[a];
        float h = hi[a];
        if (dd == 0) {
            if (p < l || p > h)
                return -1;
            continue;
        }
        float t1 = (l - p) / dd;
        float t2 = (h - p) / dd;
        if (t1 > t2) {
            float sw = t1;
            t1 = t2;
            t2 = sw;
        }
        tmin = max(tmin, t1);
        tmax = min(tmax, t2);
    }

    if (tmin > tmax || tmax < 0 || tmin > 1)
        return -1;
    return max(tmin, 0);
};

void (entity target_ent) Race_SnapshotEventTarget = {
    if (target_ent == world) {
        race_ev_ent = world;
        return;
    }
    race_ev_ent = target_ent;
    if (target_ent.solid == SOLID_BSP || target_ent.solid == SOLID_BBOX || target_ent.solid == SOLID_SLIDEBOX) {
        race_ev_bmin = target_ent.absmin + '1 1 1';
        race_ev_bmax = target_ent.absmax - '1 1 1';
        race_ev_grow = 0.0625;
    } else {
        race_ev_bmin = target_ent.absmin;
        race_ev_bmax = target_ent.absmax;
        race_ev_grow = 1.03125;
    }
};

static float (entity pl) Race_GetExactEventTime = {
    if (race_ev_ent == world || pl.race_prev_time <= 0)
        return time;

    float dt = time - pl.race_prev_time;
    if (dt <= 0 || dt > 0.05)
        return time;

    if (vlen(pl.origin - pl.race_prev_origin) < 0.01)
        return time;

    float frac = Race_SweepFraction(pl.race_prev_origin, pl.origin, pl.mins, pl.maxs, race_ev_bmin, race_ev_bmax, race_ev_grow);
    if (frac < 0)
        frac = 1;
    return pl.race_prev_time + frac * dt;
};



static void (string new_status) Race_SetServerStatus = {
    if (race_last_server_status == new_status && new_status != "")
        return;
    if (race_last_server_status != "")
        strunzone(race_last_server_status);
    race_last_server_status = strzone(new_status);
    localcmd(strcat("serverinfo status \"", new_status, "\"\n"));
};

static void (entity pl, float tno, float pc) Race_SyncPlayerInfokeys = {
    if (pl.race_synced_team != tno) {
        pl.race_synced_team = tno;
        forceinfokey(pl, "team_no", ftos(tno));
    }
    if (pl.race_synced_pc != pc) {
        pl.race_synced_pc = pc;
        forceinfokey(pl, "playerclass", ftos(pc));
    }
};

static void (string snd_cmd) Race_BroadcastSound = {
    entity e = nextent(world);
    for (float i = 0; i < 32 && e != world; i++) {
        if (e.classname == "player" && !e.has_disconnected)
            stuffcmd(e, snd_cmd);
        e = nextent(e);
    }
};

string (float sec) Race_FormatTime = {
    if (sec <= 0)
        return "0.000s";
    float mins = floor(sec / 60);
    float rem = sec - (mins * 60);
    if (mins > 0) {
        return sprintf("%d:%06.3f", mins, rem);
    }
    return sprintf("%0.3fs", rem);
};

static string (float sm) Race_SubmodeFileSuffix = {
    if (sm == RACE_SUBMODE_TOUCH)
        return "_touch";
    if (sm == RACE_SUBMODE_PRESS)
        return "_press";
    return "";
};

static string (float sm) Race_SubmodeDisplayName = {
    if (sm == RACE_SUBMODE_TOUCH)
        return "Touch Mode";
    if (sm == RACE_SUBMODE_PRESS)
        return "Press Mode";
    return "Cap Mode";
};

static string (float sm) Race_SubmodeEventType = {
    if (sm == RACE_SUBMODE_TOUCH)
        return "race_touch";
    if (sm == RACE_SUBMODE_PRESS)
        return "race_press";
    return "race_capture";
};

static string (float sm) Race_SubmodeDiscordVerb = {
    if (sm == RACE_SUBMODE_TOUCH)
        return "touched the flag in";
    if (sm == RACE_SUBMODE_PRESS)
        return "pressed the button in";
    return "captured the flag in";
};

static string () Race_RecordFilePath = {
    return strcat("race_", mapname, Race_SubmodeFileSuffix(race_submode), ".dat");
};

static string () Race_JsonFilePath = {
    return strcat("race_top10_", mapname, Race_SubmodeFileSuffix(race_submode), ".json");
};

static void () Race_SaveRecords = {
    float fd = fopen(Race_RecordFilePath(), FILE_WRITE);
    if (fd >= 0) {
        for (float i = 0; i < num_map_records; i++) {
            fputs(fd, sprintf("%0.4f\t%0.4f\t%s\t%d\t%s\n",
                map_records[i].rec_time,
                map_records[i].rec_split,
                map_records[i].racer,
                map_records[i].playerclass,
                map_records[i].date));
        }
        fclose(fd);
    }

    float jfd = fopen(Race_JsonFilePath(), FILE_WRITE);
    if (jfd >= 0) {
        fputs(jfd, strcat("{\n  \"map\": \"", mapname, "\",\n  \"records\": [\n"));
        for (float j = 0; j < num_map_records; j++) {
            string comma = (j + 1 < num_map_records) ? "," : "";
            string row_p1 = sprintf("    {\"rank\": %d, \"racer\": \"%s\", \"time\": %0.3f, \"split\": %0.3f, ",
                j + 1,
                clearString(map_records[j].racer),
                map_records[j].rec_time,
                map_records[j].rec_split);
            string row_p2 = sprintf("\"class\": \"%s\", \"date\": \"%s\"}%s\n",
                TeamFortress_GetClassName(map_records[j].playerclass),
                map_records[j].date,
                comma);
            fputs(jfd, strcat(row_p1, row_p2));
        }
        fputs(jfd, "  ]\n}\n");
        fclose(jfd);
    }
};

static string (string raw_name) Race_SanitizeRecordName = {
    string s = strdecolorize(raw_name);
    while (strlen(s) > 0 && substring(s, 0, 1) == "@") {
        s = substring(s, 1, strlen(s) - 1);
    }
    return s;
};

static void () Race_LoadRecords = {
    if (race_records_loaded && race_loaded_map == mapname && race_loaded_submode == race_submode && mapname != "")
        return;

    for (float k = 0; k < num_map_records; k++) {
        if (map_records[k].racer != "") {
            strunzone(map_records[k].racer);
            map_records[k].racer = "";
        }
        if (map_records[k].date != "") {
            strunzone(map_records[k].date);
            map_records[k].date = "";
        }
    }

    if (race_loaded_map != "")
        strunzone(race_loaded_map);
    race_loaded_map = strzone(mapname);
    race_loaded_submode = race_submode;
    race_records_loaded = TRUE;

    num_map_records = 0;
    race_best_time = 0;
    race_best_holder = "";

    float fd = fopen(Race_RecordFilePath(), FILE_READ);
    if (fd < 0)
        return;

    while (num_map_records < MAX_RACE_RECORDS) {
        string ln = fgets(fd);
        if (ln == "" || ln == string_null)
            break;
        ln = strreplace("\n", "", ln);
        float argc = tokenizebyseparator(ln, "\t");
        if (argc >= 3) {
            float t = stof(argv(0));
            if (t > 0) {
                map_records[num_map_records].rec_time = t;
                map_records[num_map_records].rec_split = stof(argv(1));
                map_records[num_map_records].racer = strzone(Race_SanitizeRecordName(argv(2)));
                map_records[num_map_records].playerclass = (argc >= 4) ? stof(argv(3)) : PC_SOLDIER;
                map_records[num_map_records].date = strzone((argc >= 5) ? argv(4) : "");
                num_map_records++;
            }
        }
    }
    fclose(fd);

    if (num_map_records > 0) {
        race_best_time = map_records[0].rec_time;
        race_best_holder = map_records[0].racer;
    }
};

static float (entity pl, float elapsed, float split) Race_InsertRecord = {
    float insert_idx = -1;
    for (float i = 0; i < num_map_records; i++) {
        if (elapsed < map_records[i].rec_time) {
            insert_idx = i;
            break;
        }
    }
    if (insert_idx == -1) {
        if (num_map_records < MAX_RACE_RECORDS) {
            insert_idx = num_map_records;
        } else {
            return 0; // Not in Top 10
        }
    }

    if (num_map_records < MAX_RACE_RECORDS) {
        num_map_records++;
    } else {
        if (map_records[MAX_RACE_RECORDS - 1].racer != "")
            strunzone(map_records[MAX_RACE_RECORDS - 1].racer);
        if (map_records[MAX_RACE_RECORDS - 1].date != "")
            strunzone(map_records[MAX_RACE_RECORDS - 1].date);
    }

    for (float j = num_map_records - 1; j > insert_idx; j--) {
        map_records[j].rec_time = map_records[j - 1].rec_time;
        map_records[j].rec_split = map_records[j - 1].rec_split;
        map_records[j].racer = map_records[j - 1].racer;
        map_records[j].playerclass = map_records[j - 1].playerclass;
        map_records[j].date = map_records[j - 1].date;
    }

    map_records[insert_idx].rec_time = elapsed;
    map_records[insert_idx].rec_split = split;
    map_records[insert_idx].racer = strzone(Race_SanitizeRecordName(pl.netname));
    map_records[insert_idx].playerclass = pl.playerclass;
    map_records[insert_idx].date = strzone(strftime(TRUE, "%Y-%m-%d %H:%M"));

    race_best_time = map_records[0].rec_time;
    race_best_holder = map_records[0].racer;

    Race_SaveRecords();
    return insert_idx + 1; // 1-based rank (1..10)
};

// Deterministic Blue spawn lookup: always returns the exact same Blue spawn on the map
entity () Race_GetBlueSpawn = {
    if (race_blue_spawn != world && race_blue_spawn.classname != "deadpoint")
        return race_blue_spawn;

    entity spot = find(world, team_str_home, "ts1");
    while (spot != world) {
        if (Activated(spot, self)) {
            race_blue_spawn = spot;
            return spot;
        }
        spot = find(spot, team_str_home, "ts1");
    }

    // Fallback if no activated ts1 found: pick first ts1 regardless of criteria
    spot = find(world, team_str_home, "ts1");
    if (spot != world) {
        race_blue_spawn = spot;
        return spot;
    }

    // Fallback: any info_player_teamspawn with team_no == 1
    spot = find(world, classname, "info_player_teamspawn");
    while (spot != world) {
        if (spot.team_no == 1) {
            race_blue_spawn = spot;
            return spot;
        }
        spot = find(spot, classname, "info_player_teamspawn");
    }

    spot = find(world, classname, "info_player_teamspawn");
    if (spot != world) {
        race_blue_spawn = spot;
        return spot;
    }

    spot = find(world, classname, "info_player_start");
    if (spot != world) {
        race_blue_spawn = spot;
        return spot;
    }

    spot = find(world, classname, "info_player_deathmatch");
    race_blue_spawn = spot;
    return spot;
};

static void () Race_CacheMapEntities = {
    num_race_cached_goals = 0;
    num_race_cached_breakables = 0;

    entity te = find(world, classname, "item_tfgoal");
    while (te != world) {
        if (num_race_cached_goals < MAX_CACHED_GOALS) {
            race_cached_goals[num_race_cached_goals] = te;
            num_race_cached_goals++;
        }
        te = find(te, classname, "item_tfgoal");
    }

    te = find(world, classname, "func_breakable");
    while (te != world) {
        if (num_race_cached_breakables < MAX_CACHED_BREAKABLES) {
            race_cached_breakables[num_race_cached_breakables] = te;
            num_race_cached_breakables++;
        }
        te = find(te, classname, "func_breakable");
    }

    race_map_ents_cached = TRUE;
};

static void (entity te) Race_ResetSingleGoalItem = {
    entity oldself;
    if (te.owner != world) {
        tfgoalitem_RemoveEffectsFromPlayer(te, te.owner);
        te.owner.has_flag = FALSE;
        RemoveFlagFollow(te.owner);
        te.owner = world;
    }
    te.goal_state = TFGS_INACTIVE;
    if (te.goal_activation & 8192)
        te.solid = SOLID_BBOX;
    else
        te.solid = SOLID_TRIGGER;
    te.movetype = 0;
    te.velocity = '0 0 0';
    te.touch = item_tfgoal_touch;
    te.origin = te.oldorigin;
    if (te.mdl != string_null) {
        oldself = self;
        self = te;
        TF_Item_ApplyGlow();
        self = oldself;
        FO_SetModel(te, te.mdl);
    }
    setsize(te, te.goal_min, te.goal_max);
    setorigin(te, te.origin);
    te.nextthink = 0;
    te.think = SUB_Null;
};

// Resets all flags, projectiles, buildings, and breakables between race runs
void () Race_ResetMapState = {
    entity te;

    if (!race_map_ents_cached && time > 0.05)
        Race_CacheMapEntities();

    // 1. Return goal items (flags/keys) immediately to their home positions
    if (race_map_ents_cached) {
        for (float i = 0; i < num_race_cached_goals; i++) {
            te = race_cached_goals[i];
            if (te != world && te.classname == "item_tfgoal")
                Race_ResetSingleGoalItem(te);
        }
    } else {
        te = find(world, classname, "item_tfgoal");
        while (te != world) {
            Race_ResetSingleGoalItem(te);
            te = find(te, classname, "item_tfgoal");
        }
    }
    flag_update = 1;
    ClientsFlagUpdate(world);

    // 2. Restore breakables
    if (race_map_ents_cached) {
        for (float j = 0; j < num_race_cached_breakables; j++) {
            te = race_cached_breakables[j];
            if (te != world && te.classname == "func_breakable") {
                setmodel(te, te.mdl);
                te.solid = SOLID_BSP;
            }
        }
    } else {
        te = find(world, classname, "func_breakable");
        while (te != world) {
            setmodel(te, te.mdl);
            te.solid = SOLID_BSP;
            te = find(te, classname, "func_breakable");
        }
    }

    // 3. Single-pass removal of active grenades, pipebombs, detpacks, buildings, backpacks, ammoboxes
    entity next_e;
    te = nextent(world);
    while (te != world) {
        next_e = nextent(te);
        string cn = te.classname;
        if (cn == "grenade" ||
            cn == "pipebomb" ||
            cn == "detpack" ||
            cn == "primer" ||
            cn == "primetimer" ||
            cn == "gastimer" ||
            cn == "backpack" ||
            cn == "ammobox" ||
            cn == "flagfollow" ||
            cn == "building_sentrygun" ||
            cn == "building_sentrygun_base" ||
            cn == "building_dispenser") {
            dremove(te);
        } else if (cn == "func_button") {
            if (te.state != STATE_BOTTOM) {
                te.state = STATE_BOTTOM;
                te.velocity = '0 0 0';
                te.nextthink = 0;
                te.think = SUB_Null;
                te.frame = 0;
                if (te.max_health > 0) {
                    te.health = te.max_health;
                    te.takedamage = DAMAGE_YES;
                }
                setorigin(te, te.pos1);
            }
        }
        te = next_e;
    }
};

static void () Race_UpdateQueuePositions = {
    num_race_active_players = 0;
    race_waiting_count = 0;

    // Single pass over client slots (1..32) to collect connected players
    entity e = nextent(world);
    for (float slot = 0; slot < 32 && e != world; slot++) {
        if (e.classname == "player" && !e.has_disconnected) {
            if (num_race_active_players < 32) {
                race_active_players[num_race_active_players] = e;
                num_race_active_players++;
            }
            if (e != race_active_racer && !e.race_afk_waiting) {
                race_waiting_count++;
            }
        }
        e = nextent(e);
    }

    // Compute 1-based queue position using only the compact connected-player array
    for (float i = 0; i < num_race_active_players; i++) {
        entity p = race_active_players[i];
        if (p == race_active_racer) {
            p.race_queue_pos = 0;
        } else {
            float pos = 1;
            for (float j = 0; j < num_race_active_players; j++) {
                entity other_p = race_active_players[j];
                if (other_p != race_active_racer && other_p != p) {
                    if (other_p.race_queue_time < p.race_queue_time ||
                        (other_p.race_queue_time == p.race_queue_time && num_for_edict(other_p) < num_for_edict(p))) {
                        pos++;
                    }
                }
            }
            p.race_queue_pos = pos;
        }
    }
};

static float (entity exclude_pl) Race_CountWaitingPlayers = {
    Race_UpdateQueuePositions();
    if (exclude_pl == race_active_racer)
        return race_waiting_count;

    float cnt = 0;
    for (float i = 0; i < num_race_active_players; i++) {
        entity e = race_active_players[i];
        if (e != world && !e.has_disconnected && e != exclude_pl && !e.race_afk_waiting)
            cnt++;
    }
    return cnt;
};

static float (entity pl) Race_IsSoloPlayer = {
    for (float i = 0; i < num_race_active_players; i++) {
        entity e = race_active_players[i];
        if (e != world && e != pl && !e.has_disconnected)
            return FALSE;
    }
    return TRUE;
};

static void (entity pl, float to_back) Race_MakeQueuedSpectator = {
    entity oldself = self;
    self = pl;

    TeamFortress_RemoveTimers();
    RemovePrimedGrenades(pl);
    RemoveFlagFollow(pl);
    Engineer_QuietlyRemoveBuildings(pl);

    if (to_back || !pl.race_queue_time)
        pl.race_queue_time = time;

    pl.race_state = RACE_STATE_NONE;
    pl.race_start_time = 0;
    pl.race_flag_split_time = 0;
    pl.has_flag = FALSE;
    pl.items &= ~(IT_KEY1 | IT_KEY2 | IT_INVULNERABILITY | IT_INVISIBILITY | IT_QUAD | IT_SUIT);

    pl.team_no = 0;
    pl.playerclass = PC_UNDEFINED;
    pl.last_playerclass = PC_UNDEFINED;
    pl.tfstate = 0;
    pl.takedamage = DAMAGE_NO;
    pl.solid = SOLID_NOT;
    pl.movetype = MOVETYPE_NOCLIP;
    pl.flags = FL_CLIENT | FL_NOTARGET;
    pl.deadflag = DEAD_NO;
    pl.health = 100;
    pl.max_health = 100;
    pl.armorvalue = 0;
    pl.armortype = 0;
    pl.weapon = 0;
    pl.current_slot = SlotNull;
    pl.weaponmodel = string_null;
    pl.model = string_null;
    pl.mdl = string_null;
    setmodel(pl, string_null);
    pl.modelindex = modelindex_null;
    pl.view_ofs = '0 0 22';
    pl.velocity = '0 0 0';
    pl.maxspeed = SPEC_MAXSPEED;
    pl.csqc_maxspeed = SPEC_MAXSPEED;
    TeamFortress_SetSpeed(pl);

    entity spot = Race_GetBlueSpawn();
    if (spot != world) {
        setorigin(pl, spot.origin + '0 0 24');
        pl.angles = spot.angles;
        pl.fixangle = 1;
    }

    Race_SyncPlayerInfokeys(pl, 0, 0);
    SetTeamName(pl);
    stuffcmd(pl, "color 0 0\n");
    UpdateClientMenu_Close(pl);

    self = oldself;
    Race_UpdateQueuePositions();
};

static float race_suppress_class_menu;
static float race_top10_pause_until;

static void (entity pl) Race_AssignActiveRacer = {
    race_active_racer = pl;
    pl.race_afk_waiting = 0;
    pl.race_state = RACE_STATE_PRERUN;
    pl.race_ready_deadline = time + 15.0;
    pl.race_last_tick = 16;
    pl.race_start_time = 0;
    pl.race_flag_split_time = 0;

    race_state_global = RACE_STATE_PRERUN;
    race_timer_start = pl.race_ready_deadline;
    race_split_time = 0;

    Race_ResetMapState();

    float chosen_pc = pl.race_saved_pc;
    if (chosen_pc < 1 || chosen_pc > 10)
        chosen_pc = PC_SOLDIER;

    pl.race_saved_pc = chosen_pc;
    pl.team_no = TEAM_BLUE;
    pl.playerclass = chosen_pc;
    pl.nextpc = chosen_pc;
    pl.last_playerclass = PC_UNDEFINED;

    Race_SyncPlayerInfokeys(pl, 1, chosen_pc);

    entity oldself = self;
    self = pl;
    SetTeamName(pl);
    stuffcmd(pl, strcat("color ", ftos(TeamFortress_TeamGetColor(TEAM_BLUE) - 1), "\n"));
    PutClientInServer();
    self = oldself;

    UpdateAllClientsTeamScores();
    Race_UpdateQueuePositions();

    // Open class selection menu so the racer can pick/change class before countdown
    UpdateClientClasses(pl, TEAM_BLUE);
    if (!race_suppress_class_menu)
        UpdateClientMenu_Class(pl);

    bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s is up on ^4BLUE^7 team! (15s to pick a class or type '^2race^7')\n", pl.netname));
    sprint(pl, PRINT_HIGH, "^2Your turn to race!^7 Pick your class (1-9) to start immediately, or type '^2race^7' (or '^3unrace^7' to spectate).\n");
    if (!race_suppress_class_menu)
        CenterPrint(pl, "\n\n\bYour turn on BLUE team!\b\nPick a class (1-9) or type '\srace\s'\n");
    Race_SetServerStatus(strcat("Pre-Race: ", pl.netname));
};

static void () Race_PromoteNextRacer = {
    if (intermission_running)
        return;

    if (race_active_racer != world) {
        if (!race_active_racer.has_disconnected && race_active_racer.classname == "player")
            return;
        race_active_racer = world;
    }

    Race_UpdateQueuePositions();

    entity best = world;
    for (float i = 0; i < num_race_active_players; i++) {
        entity e = race_active_players[i];
        if (!e.has_disconnected && !e.race_afk_waiting) {
            if (best == world || e.race_queue_time < best.race_queue_time ||
                (e.race_queue_time == best.race_queue_time && num_for_edict(e) < num_for_edict(best))) {
                best = e;
            }
        }
    }

    if (best != world) {
        Race_AssignActiveRacer(best);
    } else {
        race_state_global = RACE_STATE_NONE;
        race_timer_start = 0;
        race_split_time = 0;
        Race_SetServerStatus("Waiting for racers");
    }
};

void (entity pl) Race_OnClientConnect = {
    pl.race_queue_time = time;
    pl.race_state = RACE_STATE_NONE;
    pl.race_afk_waiting = 0;
    pl.race_synced_team = -1;
    pl.race_synced_pc = -1;
    if (pl.race_saved_pc < 1 || pl.race_saved_pc > 10)
        pl.race_saved_pc = PC_SOLDIER;

    stuffcmd(pl, "alias race \"cmd race\"\n");
    stuffcmd(pl, "alias unrace \"cmd unrace\"\n");
    stuffcmd(pl, "alias top10 \"cmd top10\"\n");
    stuffcmd(pl, "alias records \"cmd top10\"\n");
    stuffcmd(pl, "alias queue \"cmd queue\"\n");
    stuffcmd(pl, "alias mode_cap \"cmd mode_cap\"\n");
    stuffcmd(pl, "alias mode_touch \"cmd mode_touch\"\n");
    stuffcmd(pl, "alias mode_press \"cmd mode_press\"\n");
    stuffcmd(pl, "alias press \"cmd press\"\n");
};

void (entity pl) Race_OnClientDisconnect = {
    if (pl == race_active_racer) {
        race_active_racer = world;
        Race_ResetMapState();
        Race_PromoteNextRacer();
    } else {
        Race_UpdateQueuePositions();
    }
};

// Called inside PutClientInServer before normal class/equipment setup.
// Returns TRUE if the player was placed in queued spectator mode (skipping normal spawn).
float (entity pl) Race_OnPutClientInServer = {
    if (race_active_racer == world && !pl.race_afk_waiting) {
        race_active_racer = pl;
        pl.race_state = RACE_STATE_PRERUN;
        pl.race_ready_deadline = time + 15.0;
        pl.race_last_tick = 16;
        race_state_global = RACE_STATE_PRERUN;
        race_timer_start = pl.race_ready_deadline;
        race_split_time = 0;
        Race_UpdateQueuePositions();
        bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s is up on ^4BLUE^7 team! (15s to pick class and type '^2race^7')\n", pl.netname));
        Race_SetServerStatus(strcat("Pre-Race: ", pl.netname));
    }

    if (pl != race_active_racer) {
        Race_MakeQueuedSpectator(pl, FALSE);
        sprint(pl, PRINT_HIGH, sprintf("^4[RACE]^7 You are #%d in the race queue (Current racer: %s). Waiting for your turn...\n",
            pl.race_queue_pos, race_active_racer.netname));
        return TRUE;
    }

    // Active racer on Blue team
    pl.team_no = TEAM_BLUE;
    if (pl.playerclass < 1 || pl.playerclass > 10) {
        pl.playerclass = (pl.race_saved_pc >= 1 && pl.race_saved_pc <= 10) ? pl.race_saved_pc : PC_SOLDIER;
    }
    pl.race_saved_pc = pl.playerclass;
    pl.nextpc = pl.playerclass;
    Race_SyncPlayerInfokeys(pl, 1, pl.playerclass);
    return FALSE;
};

static void (entity pl) Race_PlaceAtSpawn = {
    entity spot = Race_GetBlueSpawn();
    if (spot == world)
        return;
    vector base = spot.origin + '0 0 1';
    tracebox(base, VEC_HULL_MIN, VEC_HULL_MAX, base - '0 0 32', MOVE_NOMONSTERS, pl);
    if (!trace_startsolid && trace_fraction < 1.0) {
        if (vlen(pl.origin - trace_endpos) > 0.5)
            setorigin(pl, trace_endpos);
        pl.flags |= (FL_ONGROUND | FL_JUMPRELEASED);
    } else {
        if (vlen(pl.origin - base) > 0.5)
            setorigin(pl, base);
        pl.flags &= ~FL_ONGROUND;
        pl.flags |= FL_JUMPRELEASED;
    }
};

void (entity pl) Race_PostPutClientInServer = {
    if (pl != race_active_racer)
        return;

    entity spot = Race_GetBlueSpawn();
    if (spot != world) {
        Race_PlaceAtSpawn(pl);
        pl.angles = spot.angles;
        pl.fixangle = 1;
    }

    if (pl.race_state == RACE_STATE_PRERUN || pl.race_state == RACE_STATE_COUNTDOWN) {
        pl.movetype = MOVETYPE_NONE;
        pl.velocity = '0 0 0';
        pl.tfstate |= (TFSTATE_CANT_MOVE | TFSTATE_NO_WEAPON);
        TeamFortress_SetSpeed(pl);
    } else if (pl.race_state == RACE_STATE_ARMED) {
        pl.movetype = MOVETYPE_NONE;
        pl.velocity = '0 0 0';
        pl.tfstate &= ~TFSTATE_CANT_MOVE;
        pl.tfstate |= TFSTATE_NO_WEAPON;
        TeamFortress_SetSpeed(pl);
    }
};

float (entity pl, float newteam) Race_AllowTeamChange = {
    if (pl == race_active_racer) {
        sprint(pl, PRINT_HIGH, "^4[RACE]^7 You are already on Blue team! Pick a class and type '^2race^7' to start.\n");
        return FALSE;
    }
    if (race_active_racer == world) {
        pl.race_afk_waiting = 0;
        Race_AssignActiveRacer(pl);
        return FALSE;
    }
    pl.race_afk_waiting = 0;
    Race_UpdateQueuePositions();
    sprint(pl, PRINT_HIGH, sprintf("^4[RACE]^7 Only 1 racer on Blue team at a time. You are #%d in the queue!\n", pl.race_queue_pos));
    return FALSE;
};

void (entity pl) Race_Cmd_Race;

float (entity pl, float newclass) Race_HandleClassChange = {
    if (newclass < 1 || newclass > 10) {
        sprint(pl, PRINT_HIGH, "Invalid class choice. Please use values 1-10.\n");
        return TRUE;
    }

    pl.race_saved_pc = newclass;
    pl.nextpc = newclass;

    if (pl != race_active_racer) {
        if (race_active_racer == world) {
            pl.race_afk_waiting = 0;
            Race_AssignActiveRacer(pl);
            Race_Cmd_Race(pl);
            return TRUE;
        }
        sprint(pl, PRINT_HIGH, sprintf("^4[RACE]^7 Saved class ^2%s^7 for your upcoming turn (Queue #%d).\n",
            TeamFortress_GetClassName(newclass), pl.race_queue_pos));
        UpdateClientMenu_Close(pl);
        return TRUE;
    }

    if (pl.race_state == RACE_STATE_RUNNING) {
        sprint(pl, PRINT_HIGH, sprintf("^4[RACE]^7 Class ^2%s^7 saved for your next run! (Type '^3unrace^7' to abort current run)\n",
            TeamFortress_GetClassName(newclass)));
        UpdateClientMenu_Close(pl);
        return TRUE;
    }

    // In PRERUN, COUNTDOWN, or ARMED (before timer starts): switch class immediately and start 3s countdown
    pl.playerclass = newclass;
    pl.nextpc = newclass;
    pl.race_state = RACE_STATE_PRERUN;
    UpdateClientMenu_Close(pl);
    Race_Cmd_Race(pl);
    return TRUE;
};

void (entity pl) Race_Cmd_Race = {
    if (intermission_running)
        return;

    Menu_Close(pl);
    UpdateClientMenu_Close(pl);

    if (pl.classname == "observer") {
        clientcommand(pl, "join");
        return;
    }

    pl.race_afk_waiting = 0;

    if (race_active_racer == world) {
        Race_AssignActiveRacer(pl);
        return;
    }

    if (pl != race_active_racer) {
        Race_UpdateQueuePositions();
        sprint(pl, PRINT_HIGH, sprintf("^4[RACE]^7 %s is currently racing. You are #%d in the queue!\n",
            race_active_racer.netname, pl.race_queue_pos));
        return;
    }

    if (pl.race_state == RACE_STATE_COUNTDOWN) {
        sprint(pl, PRINT_HIGH, "^4[RACE]^7 Countdown is already in progress!\n");
        return;
    }

    if (pl.race_state == RACE_STATE_RUNNING || pl.race_state == RACE_STATE_ARMED) {
        if (Race_CountWaitingPlayers(pl) > 0) {
            sprint(pl, PRINT_HIGH, "^4[RACE]^7 Run already in progress! Type '^3unrace^7' to abandon your run.\n");
            return;
        }
        sprint(pl, PRINT_HIGH, "^4[RACE]^7 Restarting run...\n");
    }

    if (pl.playerclass < 1 || pl.playerclass > 10) {
        pl.playerclass = (pl.race_saved_pc >= 1 && pl.race_saved_pc <= 10) ? pl.race_saved_pc : PC_SOLDIER;
    }
    pl.race_saved_pc = pl.playerclass;
    pl.nextpc = pl.playerclass;
    pl.last_playerclass = PC_UNDEFINED;
    Race_SyncPlayerInfokeys(pl, 1, pl.playerclass);

    // Cleanly remove any Engineer buildings/timers before resetting the map
    entity cleanup_oldself = self;
    self = pl;
    TeamFortress_RemoveTimers();
    Engineer_QuietlyRemoveBuildings(pl);
    self = cleanup_oldself;

    // Reset map and respawn racer cleanly at the fixed Blue spawn for the 3-second countdown
    Race_ResetMapState();

    pl.race_state = RACE_STATE_COUNTDOWN;
    pl.race_start_time = time + 3.0;
    pl.race_last_tick = 4;
    pl.race_flag_split_time = 0;

    race_state_global = RACE_STATE_COUNTDOWN;
    race_top10_pause_until = 0;
    race_timer_start = pl.race_start_time;
    race_split_time = 0;

    entity oldself = self;
    self = pl;
    pl.tfstate &= ~(TFSTATE_NO_WEAPON | TFSTATE_RELOADING);
    PutClientInServer();
    FO_InstantReloadAllWeapons(pl);
    pl.tfstate &= ~(TFSTATE_NO_WEAPON | TFSTATE_RELOADING);
    if (IsSlotNull(pl.current_slot) || IsSlotMelee(pl.current_slot) || pl.weapon == 0) {
        pl.current_slot = W_BestWeaponSlot();
        pl.queue_slot = SlotNull;
    }
    W_UpdateCurrentWeapon(pl);
    W_UpdateWeaponModel(pl);
    pl.movetype = MOVETYPE_NONE;
    pl.velocity = '0 0 0';
    pl.tfstate |= (TFSTATE_CANT_MOVE | TFSTATE_NO_WEAPON);
    pl.attack_finished = time + 3.05;
    TeamFortress_SetSpeed(pl);
    Menu_Close(pl);
    UpdateClientMenu_Close(pl);
    self = oldself;

    bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s (%s) started a 3-second race countdown!\n",
        pl.netname, TeamFortress_GetClassName(pl.playerclass)));
    Race_SetServerStatus(strcat("Countdown: ", pl.netname));
};

static void (entity pl, string reason, float allow_solo_repeat) Race_EndTurn = {
    entity cleanup_oldself = self;
    self = pl;
    TeamFortress_RemoveTimers();
    Engineer_QuietlyRemoveBuildings(pl);
    self = cleanup_oldself;
    Race_ResetMapState();

    pl.race_state = RACE_STATE_NONE;
    pl.race_start_time = 0;
    pl.race_flag_split_time = 0;
    pl.race_queue_time = time;

    race_top10_pause_until = 0;
    race_active_racer = world;
    race_state_global = RACE_STATE_NONE;
    race_timer_start = 0;
    race_split_time = 0;

    if (Race_CountWaitingPlayers(pl) > 0 || !allow_solo_repeat) {
        if (!allow_solo_repeat && Race_CountWaitingPlayers(pl) == 0) {
            pl.race_afk_waiting = 1;
            Race_MakeQueuedSpectator(pl, TRUE);
            sprint(pl, PRINT_HIGH, "^4[RACE]^7 Moved to spectator. Type '^2race^7' whenever you are ready to race again!\n");
        } else {
            Race_MakeQueuedSpectator(pl, TRUE);
        }
        Race_PromoteNextRacer();
    } else {
        // Solo racer on server: immediately start a fresh 15s pre-run turn on Blue team
        Race_AssignActiveRacer(pl);
    }
};

void (entity pl) Race_Cmd_Unrace = {
    if (pl != race_active_racer) {
        if (!pl.race_afk_waiting) {
            pl.race_afk_waiting = 1;
            Race_UpdateQueuePositions();
            sprint(pl, PRINT_HIGH, "^4[RACE]^7 You stepped out of the race queue. Type '^2race^7' to rejoin the queue.\n");
        } else {
            sprint(pl, PRINT_HIGH, "^4[RACE]^7 You are not currently racing. Type '^2race^7' to join the queue.\n");
        }
        return;
    }

    if (pl.race_state == RACE_STATE_RUNNING || pl.race_state == RACE_STATE_COUNTDOWN || pl.race_state == RACE_STATE_ARMED) {
        bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s abandoned the run (unrace).\n", pl.netname));
        Race_EndTurn(pl, "abandoned run", FALSE);
    } else {
        bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s yielded their turn (unrace).\n", pl.netname));
        Race_EndTurn(pl, "yielded turn", FALSE);
    }
};

void (entity pl) Race_Cmd_Top10 = {
    sprint(pl, PRINT_HIGH, sprintf("\n^4=== TOP 10 %s RECORDS: %s ===^7\n", strtoupper(Race_SubmodeDisplayName(race_submode)), mapname));
    if (num_map_records == 0) {
        sprint(pl, PRINT_HIGH, "No completions recorded on this map yet. Type '^2race^7' to set the #1 record!\n\n");
        return;
    }
    for (float i = 0; i < num_map_records; i++) {
        string split_str = (map_records[i].rec_split > 0) ? sprintf(" (flag: %s)", Race_FormatTime(map_records[i].rec_split)) : "";
        sprint(pl, PRINT_HIGH, sprintf("^3#%d^7  ^2%s^7  -  %s (%s)%s  [%s]\n",
            i + 1,
            Race_FormatTime(map_records[i].rec_time),
            map_records[i].racer,
            TeamFortress_GetClassName(map_records[i].playerclass),
            split_str,
            map_records[i].date));
    }
    sprint(pl, PRINT_HIGH, "\n");
};

void (entity pl) Race_Cmd_Queue = {
    sprint(pl, PRINT_HIGH, "\n^4=== RACE QUEUE ===^7\n");
    if (race_active_racer != world) {
        sprint(pl, PRINT_HIGH, sprintf("^2Active Racer (Blue):^7 %s (%s)\n",
            race_active_racer.netname, TeamFortress_GetClassName(race_active_racer.playerclass)));
    } else {
        sprint(pl, PRINT_HIGH, "No active racer. Type '^2race^7' to take Blue team!\n");
    }
    Race_UpdateQueuePositions();
    float total_q = 0;
    for (float pos = 1; pos <= num_race_active_players; pos++) {
        for (float i = 0; i < num_race_active_players; i++) {
            entity e = race_active_players[i];
            if (e != race_active_racer && e.race_queue_pos == pos) {
                sprint(pl, PRINT_HIGH, sprintf("  #%d: %s%s\n", pos, e.netname, e.race_afk_waiting ? " (AFK)" : ""));
                total_q++;
            }
        }
    }
    if (total_q == 0)
        sprint(pl, PRINT_HIGH, "  (Queue is empty)\n");
    sprint(pl, PRINT_HIGH, "\n");
};

void (entity pl) Race_Cmd_Press = {
    if (!race_mode || race_submode == RACE_SUBMODE_PRESS)
        return;
    if (pl != race_active_racer)
        return;

    entity b = find(world, classname, "func_button");
    while (b != world) {
        entity oldself = self;
        self = b;
        self.enemy = pl;
        activator = pl;
        button_fire();
        self = oldself;
        b = find(b, classname, "func_button");
    }
};

static void (entity pl, float elapsed, float split, float rank, float prev_best, float sm) Race_NotifyExternal = {
    string clean_name = clearString(Race_SanitizeRecordName(pl.netname));
    string cls_name = TeamFortress_GetClassName(pl.playerclass);
    string ts = ISOTimemillis();
    string ev_type = Race_SubmodeEventType(sm);
    string discord_verb = Race_SubmodeDiscordVerb(sm);

    // 1. Emit structured JSON line to server console/log and race_events.jsonl for Discord bot & Web leaderboard
    // Split into <=5-parameter sprintf calls to stay well within QuakeC VM's 8-parameter limit
    string j1 = sprintf("{\"type\":\"%s\",\"map\":\"%s\",\"player\":\"%s\",\"class\":\"%s\",",
        ev_type,
        mapname,
        clean_name,
        cls_name);
    string j2 = sprintf("\"class_id\":%d,\"time\":%0.4f,\"time_formatted\":\"%s\",\"flag_split\":%0.4f,",
        pl.playerclass,
        elapsed,
        Race_FormatTime(elapsed),
        split);
    string j3 = sprintf("\"rank\":%d,\"is_map_record\":%s,\"prev_map_record\":%0.4f,\"timestamp\":\"%s\"}",
        rank,
        (rank == 1) ? "true" : "false",
        prev_best,
        ts);
    string json_line = strcat(j1, j2, j3);

    dprint(strcat("[RACE_RECORD] ", json_line, "\n"));

    float lfd = fopen("race_events.jsonl", FILE_APPEND);
    if (lfd >= 0) {
        fputs(lfd, strcat(json_line, "\n"));
        fclose(lfd);
    }

    // 2. Optional direct Discord Webhook POST if localinfo discord_webhook is configured
    string webhook = infokey(world, "discord_webhook");
    if (webhook != string_null && webhook != "" && rank == 1) {
        string delta_msg = (prev_best > 0) ? sprintf(" (beat previous record of %s by -%0.3fs!)", Race_FormatTime(prev_best), prev_best - elapsed) : " (first record on map!)";
        string payload_a = sprintf("{\"content\": \"[NEW MAP RECORD on `%s`!] **%s** (%s) %s ",
            mapname, clean_name, cls_name, discord_verb);
        string payload_b = sprintf("**%s**%s\"}", Race_FormatTime(elapsed), delta_msg);
        uri_post(webhook, TFL_RESULT, "application/json", strcat(payload_a, payload_b));
    }
};

void (entity pl) Race_Cmd_Top10Close = {
    if (pl != race_active_racer || pl.race_state != RACE_STATE_PRERUN)
        return;
    if (race_top10_pause_until > 0) {
        race_top10_pause_until = 0;
        pl.race_ready_deadline = time + 15.0;
        pl.race_last_tick = 16;
        race_timer_start = pl.race_ready_deadline;
    }
};

static void (float highlight_rank, float sm) Race_BroadcastTop10Scoreboard = {
    if (highlight_rank < 1 || highlight_rank > 10 || num_map_records <= 0)
        return;

    float cnt = min(num_map_records, 10);
    entity e = nextent(world);
    while (e != world) {
        if ((e.classname == "player" || e.classname == "observer") && !e.has_disconnected && infokeyf(e, INFOKEY_P_CSQCACTIVE)) {
            msg_entity = e;
            WriteByte(MSG_MULTICAST, SVC_CGAMEPACKET);
            WriteByte(MSG_MULTICAST, MSG_RACE_TOP10);
            WriteByte(MSG_MULTICAST, sm);
            WriteByte(MSG_MULTICAST, highlight_rank);
            WriteByte(MSG_MULTICAST, (e == race_active_racer) ? 1 : 0);
            WriteString(MSG_MULTICAST, mapname);
            WriteByte(MSG_MULTICAST, cnt);
            for (float i = 0; i < cnt; i++) {
                WriteString(MSG_MULTICAST, map_records[i].racer);
                WriteByte(MSG_MULTICAST, map_records[i].playerclass);
                WriteFloat(MSG_MULTICAST, map_records[i].rec_time);
                WriteFloat(MSG_MULTICAST, map_records[i].rec_split);
            }
            multicast('0 0 0', MULTICAST_ONE_R_NOSPECS);
        }
        e = nextent(e);
    }
};

static void (entity pl, float sm) Race_CompleteRun = {
    if (!race_mode || pl != race_active_racer || pl.race_state != RACE_STATE_RUNNING)
        return;

    float ev_time = Race_GetExactEventTime(pl);
    race_ev_ent = world;
    float elapsed = max(0.001, floor((ev_time - pl.race_start_time) * 1000 + 0.5) / 1000);
    float split = (sm == RACE_SUBMODE_CAP) ? pl.race_flag_split_time : 0;
    float prev_map_best = race_best_time;
    float prev_pb = pl.race_best_personal;

    race_last_time = elapsed;

    if (prev_pb == 0 || elapsed < prev_pb)
        pl.race_best_personal = elapsed;

    float rank = Race_InsertRecord(pl, elapsed, split);

    string action_verb = "captured";
    string banner_label = "CAPTURE TIME:";
    if (sm == RACE_SUBMODE_TOUCH) {
        action_verb = "touched the flag";
        banner_label = "TOUCH TIME:";
    } else if (sm == RACE_SUBMODE_PRESS) {
        action_verb = "pressed the button";
        banner_label = "PRESS TIME:";
    }

    string split_info = (split > 0) ? sprintf(" [Flag Split: %s | Return: %s]", Race_FormatTime(split), Race_FormatTime(max(0.001, elapsed - split))) : "";
    bprint(PRINT_HIGH, "\n^4================================================^7\n");
    if (rank == 1) {
        string diff_str = (prev_map_best > 0) ? sprintf(" ^2(-%0.3fs!)^7", prev_map_best - elapsed) : "";
        bprint(PRINT_HIGH, sprintf("^3*** NEW %s RECORD ON %s! ***^7\n", strtoupper(Race_SubmodeDisplayName(sm)), strtoupper(mapname)));
        bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s (%s) %s in ^2%s^7%s%s\n",
            pl.netname, TeamFortress_GetClassName(pl.playerclass), action_verb, Race_FormatTime(elapsed), diff_str, split_info));
        stuffcmd(pl, "play misc/power.wav\n");
    } else if (rank > 1 && rank <= 10) {
        bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s (%s) %s in ^2%s^7 -- ^3#%d Top 10 Time on %s!^7%s\n",
            pl.netname, TeamFortress_GetClassName(pl.playerclass), action_verb, Race_FormatTime(elapsed), rank, mapname, split_info));
    } else {
        bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s (%s) %s in ^2%s^7!%s\n",
            pl.netname, TeamFortress_GetClassName(pl.playerclass), action_verb, Race_FormatTime(elapsed), split_info));
    }
    bprint(PRINT_HIGH, "^4================================================^7\n\n");

    string rank_banner = (rank == 1) ? "\sNEW MAP RECORD (#1)!\s" : ((rank > 0) ? sprintf("Map Rank: #%d", rank) : "");
    CenterPrint(pl, strcat("\n\n\b", banner_label, "\b ", Race_FormatTime(elapsed), "\n", rank_banner, "\n"));

    Race_NotifyExternal(pl, elapsed, split, rank, prev_map_best, sm);

    // Complete turn and rotate queue (or start new 15s prerun if solo)
    // If this run made the Top 10, show the scoreboard first; closing it opens the Class Menu for the racer
    if (rank >= 1 && rank <= 10) {
        race_suppress_class_menu = TRUE;
        Race_EndTurn(pl, "completed run", TRUE);
        race_suppress_class_menu = FALSE;
        if (race_active_racer != world && race_active_racer.race_state == RACE_STATE_PRERUN) {
            race_top10_pause_until = time + 5.0;
            race_active_racer.race_ready_deadline = time + 20.0;
            race_active_racer.race_last_tick = 16;
            race_timer_start = 0;
        }
        Race_BroadcastTop10Scoreboard(rank, sm);
    } else {
        Race_EndTurn(pl, "completed run", TRUE);
    }
};

void (entity pl) Race_OnFlagPickup = {
    if (!race_mode || pl != race_active_racer || pl.race_state != RACE_STATE_RUNNING)
        return;

    if (race_submode == RACE_SUBMODE_TOUCH) {
        Race_CompleteRun(pl, RACE_SUBMODE_TOUCH);
        return;
    }

    if (race_submode != RACE_SUBMODE_CAP)
        return;

    if (pl.race_flag_split_time > 0)
        return;

    float split_ev_time = Race_GetExactEventTime(pl);
    race_ev_ent = world;
    pl.race_flag_split_time = max(0.001, floor((split_ev_time - pl.race_start_time) * 1000 + 0.5) / 1000);
    race_split_time = pl.race_flag_split_time;

    bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s grabbed the enemy flag at ^3%s^7!\n",
        pl.netname, Race_FormatTime(pl.race_flag_split_time)));
};

void (entity pl) Race_OnFlagCapture = {
    if (!race_mode || race_submode != RACE_SUBMODE_CAP)
        return;
    Race_CompleteRun(pl, RACE_SUBMODE_CAP);
};

void (entity pl) Race_OnButtonPress = {
    if (!race_mode || race_submode != RACE_SUBMODE_PRESS)
        return;
    Race_CompleteRun(pl, RACE_SUBMODE_PRESS);
};

void (entity pl, float newmode) Race_Cmd_SetSubmode = {
    if (pl != race_active_racer) {
        sprint(pl, PRINT_HIGH, "^4[RACE]^7 Only the current racer can change the race mode.\n");
        return;
    }

    if (newmode != RACE_SUBMODE_CAP && newmode != RACE_SUBMODE_TOUCH && newmode != RACE_SUBMODE_PRESS)
        newmode = RACE_SUBMODE_CAP;

    if (race_submode == newmode) {
        sprint(pl, PRINT_HIGH, sprintf("^4[RACE]^7 Already in ^2%s^7.\n", Race_SubmodeDisplayName(newmode)));
        return;
    }

    race_submode = newmode;
    localcmd(strcat("localinfo race_submode ", ftos(newmode), "\n"));

    race_last_time = 0;
    race_split_time = 0;
    race_records_loaded = FALSE;
    Race_LoadRecords();

    bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s switched race mode to ^2%s^7!\n",
        pl.netname, Race_SubmodeDisplayName(newmode)));

    if (race_active_racer != world &&
        (race_active_racer.race_state == RACE_STATE_RUNNING || race_active_racer.race_state == RACE_STATE_COUNTDOWN || race_active_racer.race_state == RACE_STATE_ARMED)) {
        Race_EndTurn(race_active_racer, "mode changed", TRUE);
    }
};

void (entity pl) Race_OnPlayerDie = {
    if (!race_mode || pl != race_active_racer)
        return;

    if (pl.race_state == RACE_STATE_RUNNING || pl.race_state == RACE_STATE_COUNTDOWN || pl.race_state == RACE_STATE_ARMED) {
        float run_dur = max(0, time - pl.race_start_time);
        bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s died -- run ended (%s).\n", pl.netname, Race_FormatTime(run_dur)));
    }
    Race_EndTurn(pl, "died", TRUE);
};

static float (entity pl) Race_HasFirstInput = {
    if (input_movevalues != '0 0 0' || pl.movement != '0 0 0')
        return TRUE;
    if (pl.button0 || pl.button2 || (input_buttons & (BUTTON_ATTACK | BUTTON_JUMP | BUTTON_SPECIAL1 | BUTTON_SPECIAL2)))
        return TRUE;
    switch (pl.impulse) {
        case TF_GRENADE_1:
        case TF_GRENADE_2:
        case TF_GRENADE_T:
        case TF_GRENADE_PT_1:
        case TF_GRENADE_PT_2:
        case TF_DASH:
        case TF_DETPACK:
        case TF_DETPACK_5:
        case TF_DETPACK_20:
        case TF_DETPACK_50:
        case TF_SPECIAL_SKILL1:
        case TF_SPECIAL_SKILL2:
            return TRUE;
    }
    return FALSE;
};

static void (entity r) Race_StartRunOnInput = {
    r.race_state = RACE_STATE_RUNNING;
    r.race_start_time = time;
    r.race_last_tick = 91;
    r.race_flag_split_time = 0;

    race_state_global = RACE_STATE_RUNNING;
    race_timer_start = time;
    race_split_time = 0;

    Race_PlaceAtSpawn(r);
    r.movetype = MOVETYPE_WALK;
    r.velocity = '0 0 0';
    r.angles_x = r.v_angle_x / -3;
    r.angles_y = r.v_angle_y;
    r.angles_z = 0;
    r.race_prev_origin = r.origin;
    r.race_prev_time = time;
    r.tfstate &= ~(TFSTATE_CANT_MOVE | TFSTATE_NO_WEAPON);
    r.attack_finished = 0;

    entity oldself = self;
    self = r;
    if (IsSlotNull(r.current_slot) || IsSlotMelee(r.current_slot) || r.weapon == 0) {
        r.current_slot = W_BestWeaponSlot();
        r.queue_slot = SlotNull;
    }
    W_UpdateCurrentWeapon(r);
    TeamFortress_SetSpeed(r);
    W_UpdateWeaponModel(r);
    self = oldself;

    Race_SetServerStatus(strcat("Racing: ", r.netname));
};

void (entity pl) Race_PreThink = {
    if (pl != race_active_racer) {
        // Queued spectator: ensure they cannot touch triggers/items or take damage
        if (pl.team_no != 0 || pl.solid != SOLID_NOT || pl.movetype != MOVETYPE_NOCLIP) {
            Race_MakeQueuedSpectator(pl, FALSE);
        } else if (pl.csqc_maxspeed <= 0 || (pl.tfstate & TFSTATE_CANT_MOVE)) {
            pl.tfstate &= ~TFSTATE_CANT_MOVE;
            TeamFortress_SetSpeed(pl);
        }
        return;
    }

    // Active racer in ARMED state: start run on first input, stay suspended (no gravity) until then
    if (pl.race_state == RACE_STATE_ARMED) {
        if (Race_HasFirstInput(pl)) {
            Race_StartRunOnInput(pl);
            return;
        }
        Race_PlaceAtSpawn(pl);
        pl.movetype = MOVETYPE_NONE;
        pl.velocity = '0 0 0';
        pl.angles_x = pl.v_angle_x / -3;
        pl.angles_y = pl.v_angle_y;
        pl.angles_z = 0;
        if (pl.tfstate & TFSTATE_CANT_MOVE) {
            pl.tfstate &= ~TFSTATE_CANT_MOVE;
            TeamFortress_SetSpeed(pl);
        }
        pl.tfstate |= TFSTATE_NO_WEAPON;
        pl.attack_finished = time + 0.1;
        RemovePrimedGrenades(pl);
        return;
    }

    // Active racer in PRERUN or COUNTDOWN: keep suspended at the fixed Blue spawn pad with 0 velocity
    if (pl.race_state == RACE_STATE_PRERUN || pl.race_state == RACE_STATE_COUNTDOWN) {
        Race_PlaceAtSpawn(pl);
        pl.movetype = MOVETYPE_NONE;
        pl.velocity = '0 0 0';
        pl.tfstate |= (TFSTATE_CANT_MOVE | TFSTATE_NO_WEAPON);
        pl.attack_finished = time + 0.2;
        RemovePrimedGrenades(pl);
    }
};

void (entity pl) Race_PostThink = {
    if (pl == race_active_racer && pl.race_state == RACE_STATE_RUNNING) {
        pl.race_prev_origin = pl.origin;
        pl.race_prev_time = time;
    }
};

void () Race_Controller_Think = {
    self.nextthink = time + 0.05;

    if (intermission_running)
        return;

    if (race_active_racer != world && (race_active_racer.has_disconnected || race_active_racer.classname != "player")) {
        race_active_racer = world;
        Race_ResetMapState();
    }

    if (race_active_racer == world) {
        Race_PromoteNextRacer();
        return;
    }

    entity r = race_active_racer;

    if (r.race_state == RACE_STATE_PRERUN) {
        if (race_top10_pause_until > 0) {
            if (time < race_top10_pause_until) {
                r.race_ready_deadline = time + 15.0;
                r.race_last_tick = 16;
                race_timer_start = 0;
                return;
            }
            race_top10_pause_until = 0;
            r.race_ready_deadline = time + 15.0;
            r.race_last_tick = 16;
            race_timer_start = r.race_ready_deadline;
            UpdateClientClasses(r, TEAM_BLUE);
            UpdateClientMenu_Class(r);
        }
        float rem = ceil(r.race_ready_deadline - time);
        if (rem < r.race_last_tick && rem > 0) {
            r.race_last_tick = rem;
            if (rem == 10 || rem <= 5) {
                sprint(r, PRINT_HIGH, sprintf("^4[RACE]^7 %d second%s left to type '^2race^7' before moving to back of queue!\n",
                    rem, (rem == 1) ? "" : "s"));
                if (rem <= 3)
                    stuffcmd(r, "play buttons/switch04.wav\n");
            }
        }
        if (time >= r.race_ready_deadline) {
            if (Race_IsSoloPlayer(r)) {
                sprint(r, PRINT_HIGH, "^4[RACE]^7 Ready timer expired -- pick a class or type '^2race^7' (or '^3unrace^7' to spectate).\n");
                Race_EndTurn(r, "15s timeout", TRUE);
            } else {
                bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s did not start within 15 seconds and was moved to the back of the queue.\n", r.netname));
                Race_EndTurn(r, "15s timeout", FALSE);
            }
            return;
        }
    } else if (r.race_state == RACE_STATE_COUNTDOWN) {
        self.nextthink = time + 0.013;
        float cd_rem = ceil(r.race_start_time - time);
        if (cd_rem < r.race_last_tick && cd_rem >= 1) {
            r.race_last_tick = cd_rem;
            CenterPrint(r, strcat("\n\n\bRace starts in:\b ", ftos(cd_rem), "...\n\nClass: ", TeamFortress_GetClassName(r.playerclass), "\n"));
            Race_BroadcastSound("play buttons/switch04.wav\n");
        }
        if (time >= r.race_start_time) {
            // GO! Enter ARMED state: suspended at spawn, timer starts on first input (5s grace period)
            r.race_state = RACE_STATE_ARMED;
            r.race_ready_deadline = time + RACE_ARMED_GRACE_TIME;
            r.race_last_tick = 6;
            r.race_flag_split_time = 0;

            r.movetype = MOVETYPE_NONE;
            r.velocity = '0 0 0';
            r.tfstate &= ~TFSTATE_CANT_MOVE;
            r.tfstate |= TFSTATE_NO_WEAPON;
            TeamFortress_SetSpeed(r);

            race_state_global = RACE_STATE_ARMED;
            race_timer_start = r.race_ready_deadline;
            race_split_time = 0;

            CenterPrint(r, "\n\n\bGO!\b\n");
            Race_BroadcastSound("play misc/talk.wav\n");
        }
    } else if (r.race_state == RACE_STATE_ARMED) {
        float arm_rem = ceil(r.race_ready_deadline - time);
        if (arm_rem < r.race_last_tick && arm_rem > 0) {
            r.race_last_tick = arm_rem;
            if (arm_rem <= 3)
                stuffcmd(r, "play buttons/switch04.wav\n");
        }
        if (time >= r.race_ready_deadline) {
            bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s's attempt ended -- no input within 5 seconds after GO!\n", r.netname));
            CenterPrint(r, "\n\n\bRUN FAILED!\b\nNo input within 5s after GO!\n");
            stuffcmd(r, "play misc/medkey.wav\n");
            Race_EndTurn(r, "5s start timeout", TRUE);
            return;
        }
    } else if (r.race_state == RACE_STATE_RUNNING) {
        float run_elapsed = time - r.race_start_time;
        float run_rem = ceil(RACE_MAX_RUN_TIME - run_elapsed);
        if (run_rem < r.race_last_tick && run_rem > 0) {
            r.race_last_tick = run_rem;
            if (run_rem == 10 || run_rem <= 5) {
                sprint(r, PRINT_HIGH, sprintf("^4[RACE]^7 %d second%s left before 90s run time limit!\n",
                    run_rem, (run_rem == 1) ? "" : "s"));
                if (run_rem <= 3)
                    stuffcmd(r, "play buttons/switch04.wav\n");
            }
        }
        if (run_elapsed >= RACE_MAX_RUN_TIME) {
            bprint(PRINT_HIGH, sprintf("^4[RACE]^7 %s's run FAILED -- exceeded the 90.0s maximum run time!\n", r.netname));
            CenterPrint(r, "\n\n\bRUN FAILED!\b\n90-second time limit reached\n");
            stuffcmd(r, "play misc/medkey.wav\n");
            Race_EndTurn(r, "90s time limit", TRUE);
            return;
        }
    }
};

void () Race_Init = {
    race_mode = 1;
    float saved_sm = stof(infokey(world, "race_submode"));
    if (saved_sm == RACE_SUBMODE_TOUCH || saved_sm == RACE_SUBMODE_PRESS)
        race_submode = saved_sm;
    else
        race_submode = RACE_SUBMODE_CAP;
    clanbattle = 0;
    quadmode = 0;
    duelmode = 0;
    cb_prematch = 0;
    org_game = 1;
    login_required = 0;

    race_top10_pause_until = 0;
    race_blue_spawn = world;
    race_pending_capture_player = world;
    race_last_time = 0;
    race_split_time = 0;
    race_map_ents_cached = FALSE;
    num_race_active_players = 0;
    race_waiting_count = 0;
    if (race_last_server_status != "") {
        strunzone(race_last_server_status);
        race_last_server_status = "";
    }

    if (race_active_racer == world || race_active_racer.has_disconnected || race_active_racer.classname != "player") {
        race_active_racer = world;
        race_state_global = RACE_STATE_NONE;
        race_timer_start = 0;
    }

    Race_GetBlueSpawn();
    Race_LoadRecords();
    Race_CacheMapEntities();

    if (race_controller_ent == world) {
        race_controller_ent = spawn();
        race_controller_ent.classname = "race_controller";
        race_controller_ent.think = Race_Controller_Think;
        race_controller_ent.nextthink = time + 0.1;
    }
    bprint(PRINT_HIGH, strcat("^4[RACE]^7 QWTF Live Standalone Race Mode initialized on ", mapname, "\n"));
};

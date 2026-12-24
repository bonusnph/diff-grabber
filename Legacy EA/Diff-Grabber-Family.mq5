//+------------------------------------------------------------------+
//|                                                 Diff-Grabber.mq5 |
//|                                  Copyright 2025, MetaQuotes Ltd. |
//|                                             https://www.mql5.com |
//+------------------------------------------------------------------+
#property copyright "Copyright 2025, MetaQuotes Ltd."
#property link      "https://www.mql5.com"

// EA Version constant (single source of truth)
#define EA_VERSION "1.37"
#define INTERNAL_BROKER_ERROR "Internal broker command error"
#property version EA_VERSION

// Local expiry lock. Used only when input_api_auth_enabled = false (no API).
// Format: "YYYY.MM.DD" — EA stops after 23:59:59 local PC time on this date. Empty = no lock.
string g_lock_expire_date = "2026.12.27";
// Re-check stored expiry once per hour. Init still validates immediately.
int    g_expire_check_interval_sec = 3600;
bool   g_expire_stop = false;

// =============================
// EA Heading Master–Slave (MT5)
// - Cross-terminal file sync via Common Files
// - Master/Slave roles
// - Open/Close thresholds by points
// - Cooldown, max open pairs
// - Smart Sync (lightweight) and Dry Run mode
// - Display Monitor using labels (no Comment)
// - Hedge/Netting note: this skeleton assumes Hedge accounts for simplicity
// =============================

// -----------------------------
// Inputs
// -----------------------------
// Reconcile actions when desync detected
enum ReconcileMode { RECONCILE_CLOSE = 0, RECONCILE_REOPEN = 1 };
// Dry run handshake behavior for testing (configured on Master; Slave inherits)
enum DryRunHandshakeMode { DRY_NONE = 0, DRY_WRITE_CMD_ONLY = 1, DRY_WRITE_CMD_AND_FAKE_ACK = 2 };
// EA role selection
enum Role { ROLE_MASTER = 0, ROLE_SLAVE = 1 };
// Master fixed side direction
enum MasterSide { SIDE_BUY = 0, SIDE_SELL = 1, SIDE_AUTO = 2 };
input Role   input_role                     = ROLE_MASTER;   // Scope: Both — select EA role (ROLE_MASTER or ROLE_SLAVE)
string input_channel_id               = "A01";         // Scope: Both — channel identifier (must match across peers)
string input_shared_dir               = "";            // Scope: Both — legacy (unused); Common Files is used by default
string input_symbol                   = "";            // Scope: Both — empty uses current chart symbol
bool   input_verbose_journal_logs     = true;          // Scope: Both — emit concise Journal logs for key events

// File logging (per-channel)
bool   input_enable_file_logs         = true;          // Scope: Both — write debug logs to Common Files
int    input_log_retain_hours         = 24;            // Scope: Both — retain logs newer than N hours

// Display monitor width (pixels)
int    input_display_width_pixels      = 520;           // Scope: Both — width of Display Monitor background (pixels)

// Master decision parameters
int    input_slippage_points          = 10;            // Scope: Both — slippage (points)
input MasterSide input_master_side          = SIDE_AUTO;     // Scope: Master — master direction (Slave auto-opposite)
input double input_lot                      = 0.01;          // Scope: Master — lot size for orders (applies to Master and Slave)
double g_max_lots                     = 0.15;           // Maximum lot size per order (edit here)

// Centralized mode control (Master only)
bool   input_trading_positive_swap        = false;    // Scope: Master — Positive Swap mode: true=optimize for positive swap (disable scheduled/threshold/force-close; weekend only), false=enable scheduled/threshold/force-close

// Positive Swap override (Master only)
int    input_pswap_close_th_points        = 10000;     // Scope: Master — close threshold to enforce during positive swap window (03:00-05:30 local, non-Saturday)

// Positive Swap Thursday auto-open (Master only)
string input_swap_thursday_open_time    = "03:30";   // Scope: Master — Thursday auto-open time (HH:mm, local)
double input_swap_trading_lots    = 0.01;       // Scope: Master — lots for Thursday auto-open

#define input_lot_master input_lot
#define input_lot_slave  input_lot
int    input_open_threshold_points    = 20;            // Scope: Master — open threshold (points)
int    input_close_threshold_points   = 20;             // Scope: Master — close threshold (points). Previous: 20
int    input_open_cooldown_seconds    = 900;           // Scope: Master — open cooldown after an open. Previous: 300
int    input_close_cooldown_seconds   = 180;           // Scope: Master — close cooldown after both sides opened. Previous: 60
// Cooldown rolls once when that timer starts. The value is inclusive.
// A false flag uses the matching input cooldown.
bool   g_open_cooldown_random_enabled  = false;
int    g_open_cooldown_min_seconds    = 900;
int    g_open_cooldown_max_seconds    = 1800;
bool   g_close_cooldown_random_enabled = true;
int    g_close_cooldown_min_seconds   = 900;
int    g_close_cooldown_max_seconds   = 3600;
int    input_max_open_pairs           = 1;             // Scope: Master — max concurrent pairs

// Profit shave. Not an EA input. Orders still fill at the live quote.
// Open rolls once each time diff reaches the low threshold.
// A hit opens at g_open_shave_threshold_points. A miss uses input_open_threshold_points.
int    g_open_shave_threshold_points  = 0;
int    g_open_low_threshold_percent   = 50;
// Close rolls once when both sides are open, after the close cooldown.
// A miss closes at input_close_threshold_points. A hit waits for a loss of
// open edge * g_close_loss_percent_of_edge / 100.
int    g_close_loss_round_percent     = 30;
int    g_close_loss_percent_of_edge   = 30;

// Raw stability check (alternative to averaging - Master only)
bool   input_raw_stability_enabled   = true;         // Scope: Master — enable raw stability check (alternative to averaging)
int    input_raw_stability_ticks     = 3;             // Scope: Master — consecutive stable ticks required
int    input_raw_stability_timeout_ms = 500;          // Scope: Master — max wait time for stability confirmation (ms)
int    input_raw_hysteresis_offset   = 10;           // Scope: Master — hysteresis offset below threshold for reset (points)

// Averaged diff gating (Master-only)
bool   input_avg_filter_enabled       = true;         // Scope: Master — enable EMA-based averaged diff gating
int    input_avg_period               = 9;             // Scope: Master — EMA period (ticks)
bool   input_use_prefilter_median     = true;          // Scope: Master — apply median pre-filter before EMA
int    input_prefilter_window         = 3;             // Scope: Master — median window (odd 3/5)
bool   input_real_confirm_enabled     = true;          // Scope: Master — require real diff confirmation after averaged trigger
int    input_confirm_ticks            = 2;             // Scope: Master — consecutive ticks to confirm
int    input_confirm_timeout_ms       = 300;           // Scope: Master — max wait for confirmation (ms)
int    input_diff_hysteresis_points   = 0;             // Scope: Master — hysteresis added to thresholds when averaging is enabled (points)
int    input_epsilon_diff_points      = 1;             // Scope: Master — small margin for real confirm (points)
int    input_avg_signal_cooldown_ms   = 400;           // Scope: Master — signal-level cooldown after order (ms)

// Time-Gate Filter (DTG — Master only)
bool   input_time_gate_enabled            = false;        // Scope: Master — enable Time-Gate: diff must hold above threshold for N ms before fire
int    input_time_gate_open_ms            = 200;          // Scope: Master — ms diff must persist above open threshold before fire
int    input_time_gate_close_ms           = 200;          // Scope: Master — ms diff must persist above close threshold before fire
int    input_time_gate_hysteresis_offset  = 5;            // Scope: Master — pts below threshold that resets the timer
int    input_time_gate_timeout_ms         = 2000;         // Scope: Master — max ms to wait; resets and restarts if exceeded

// Drift Persistence Monitor (DPM — Master only)
bool   input_dpm_enabled      = false;  // Scope: Master — enable DPM background observer (independent of signal mode)
bool   input_dpm_csv_enabled  = false;  // Scope: Master — write DPM events to CSV file
int    input_dpm_hud_rows     = 5;      // Scope: Master — recent events shown on HUD (0 = stats only)
bool   input_dpm_track_open   = true;   // Scope: Master — observe open-side persistence
bool   input_dpm_track_close  = true;   // Scope: Master — observe close-side persistence
int    input_dpm_open_th1     = 15;     // Scope: Master — open observe threshold level 1 (pts)
int    input_dpm_open_th2     = 25;     // Scope: Master — open observe threshold level 2 (pts)
int    input_dpm_open_th3     = 40;     // Scope: Master — open observe threshold level 3 (pts)
int    input_dpm_close_th1    = 15;     // Scope: Master — close observe threshold level 1 (pts)
int    input_dpm_close_th2    = 25;     // Scope: Master — close observe threshold level 2 (pts)
int    input_dpm_close_th3    = 40;     // Scope: Master — close observe threshold level 3 (pts)

// Zone Stability Filter (works with all modes - Master only)
bool   input_zone_stability_enabled    = true;     // Scope: Master — enable zone stability check for all modes
int    input_zone_stability_ticks      = 7;        // Scope: Master — consecutive ticks required in positive zone
int    input_zone_negative_threshold   = -1;        // Scope: Master — threshold for negative zone detection (points)

// Quality guards
int    input_max_spread_points_self   = 50;            // Scope: Master — block if own spread exceeds (points)
int    input_max_spread_points_peer   = 50;            // Scope: Master — check peer spread before opening (points)
int    input_quotes_fresh_ms          = 400;           // Scope: Master — maximum acceptable quote age (ms)
int    input_file_poll_ms             = 5;             // Scope: Master — background file polling cadence (ms)
int    input_magic_number_base        = 0;        // Scope: Master — magic base per channel/symbol
bool   input_retry_on_requote         = true;          // Scope: Master — retry on requote/off quotes
int    input_max_retries              = 20;            // Scope: Master — max retry attempts

// Smart Sync timeouts
int    input_cmd_expire_ms            = 30000;         // Scope: Master — command expiry (ms)
int    input_ack_timeout_ms           = 10000;         // Scope: Master — ack wait timeout (ms)
int    input_heartbeat_timeout_ms     = 5000;          // Scope: Master — peer heartbeat stale threshold (ms)
bool   input_enable_heartbeat_retry   = true;          // Scope: Both — enable retry mechanism for heartbeat file reads (improves reliability, adds 10-30ms latency)
ReconcileMode input_reconcile_mode    = RECONCILE_CLOSE;// Scope: Master — desync handling policy (CLOSE/REOPEN)
int    input_reconcile_interval_ms    = 500;           // Scope: Master — reconcile cadence (ms)
int    input_reconcile_freeze_seconds = 8;             // Scope: Master — freeze reconcile for N seconds after both sides open
int    input_journal_rotate_max_kb    = 256;           // Scope: Master — journal rotation max size (KB)

// Dry Run (configured on Master only; Slave uses master's config automatically)
bool   input_dry_run_enabled          = false;         // Scope: Master — enable Dry Run (no real trading)
DryRunHandshakeMode input_dry_run_handshake_mode = DRY_NONE; // Scope: Master — NONE/WRITE_CMD_ONLY/WRITE_CMD_AND_FAKE_ACK
int    input_dry_run_inject_delay_ms  = 0;             // Scope: Master — inject IO latency (ms)
int    input_dry_run_drop_rate_percent= 0;             // Scope: Master — random drop rate for cmd/ack writes (0-100)
int    input_dry_run_override_cmd_expire_ms = 0;       // Scope: Master — override cmd expiry in dry run (ms)
bool   input_dry_run_suppress_heartbeat   = false;     // Scope: Master — suppress heartbeat for testing

// Debug UI (Master only)
bool   input_debug_buttons_enabled     = true;         // Scope: Master — show Open/Close test buttons (simulate diffOpen/diffClose)
// Reset Stats button (Master only)
bool   input_reset_stats_button_enabled = true;       // Scope: Master — show Reset Stats button next to Close Only
// Cooldown display (Master only)
bool   input_show_cooldown_info        = true;        // Scope: Master — show cooldown info line on display

// Extended controls (Master-only; synced to Slave via config)
input double input_min_balance_master_usd    = 0.00;          // Scope: Master — minimum balance required on Master to allow new open
input double input_min_balance_slave_usd     = 0.00;          // Scope: Master — minimum balance required on Slave to allow new open

#include "NewsCalendar.mqh"

double input_initial_capital_usd       = 0.00;          // Scope: Master — initial capital for profit calculation

// Scheduled Close Only Mode (Master only)
bool   input_scheduled_close_only_enabled = true;     // Scope: Master — enable scheduled close only mode
string input_close_only_start_time        = "02:00";   // Scope: Master — start time for close only mode (HH:mm format)
string input_close_only_end_time          = "06:00";   // Scope: Master — end time for close only mode (HH:mm format)

// Weekend Close Only (Master only; enforced regardless of input_scheduled_close_only_enabled)
bool   input_sat_close_only_enabled       = true;           // Scope: Master — enable weekend close-only (Sat start -> Mon end)
string input_sat_close_only_start_time    = "02:00";   // Scope: Master — Saturday start time (HH:mm)
string input_mon_close_only_end_time      = "08:00";   // Scope: Master — Monday end time (HH:mm)

// Close Threshold Scheduler (Master only)
bool   input_close_th_schedule_enabled    = false;    // Scope: Master — enable scheduled close threshold changes
string input_close_th_time1               = "02:00";  // HH:mm — schedule slot 1
int    input_close_th_value1              = 10;       // points — threshold at time1
string input_close_th_time2               = "02:20";  // HH:mm — schedule slot 2
int    input_close_th_value2              = 5;       // points — threshold at time2
string input_close_th_time3               = "02:40";  // HH:mm — schedule slot 3
int    input_close_th_value3              = 0;        // points — threshold at time3
string input_close_th_time4               = "03:00";  // HH:mm — schedule (prevent close time)
int    input_close_th_value4              = 10000;    // points — threshold at time4
string input_close_th_time5               = "05:30";  // HH:mm — schedule reset to initial close threshold
string input_close_th_time6               = "06:00";  // HH:mm — schedule freeze close threshold all day

// Force Close at Time (Master only)
bool   input_force_close_time_enabled     = false;    // Scope: Master — enable daily forced close at a specific time
string input_force_close_time             = "02:30";  // Scope: Master — time to force close all (HH:mm)

// ========================================
// API System Configuration
// ========================================

// Master API Switch
bool   input_api_enabled = false;                  // Scope: Both — Enable/Disable ALL API features

// Authorization API (when false, expiry is g_lock_expire_date at the top of this file)
bool   input_api_auth_enabled = false;              // Scope: Both — Enable account authorization via API
string input_api_auth_url = "https://script.google.com/macros/s/AKfycbzyxxyRp3xJSe501Cd4BrW-ZbAIJegZ8O5OG-AMKiz4bx3RA5A4ursYIPVKJYok--zS/exec?action=auth";                    // Scope: Both — Authorization API endpoint URL
int    input_api_auth_interval_hours = 12;         // Scope: Both — Authorization check interval (hours)

// Signal API (Master only)
bool   input_api_signal_enabled = false;           // Scope: Master — Enable signal fetching via API
string input_api_signal_url = "https://script.google.com/macros/s/AKfycbzyxxyRp3xJSe501Cd4BrW-ZbAIJegZ8O5OG-AMKiz4bx3RA5A4ursYIPVKJYok--zS/exec?action=signal";                  // Scope: Master — Signal API endpoint URL
int    input_api_signal_interval_hours = 1;        // Scope: Master — Signal fetch interval (hours)
bool   input_api_signal_auto_apply = true;         // Scope: Master — Auto-apply signal to master_side
double input_api_signal_min_confidence = 0.0;      // Scope: Master — Minimum confidence to apply signal (0.0-1.0)
bool   input_api_signal_auto_detect_side = true;   // Scope: Master — Auto-detect master side from existing orders on init

// Fast Polling (Signal only — auth stays at original interval)
bool   input_api_fast_polling = false;              // Scope: Master — Enable fast signal polling
int    input_api_fast_polling_interval_seconds = 300;// Scope: Master — Fast polling interval (seconds, default 60)


// ========================================
// TP/SL Active Diff Close Level-1 (Master only)
// Uses averaging/stability confirmation before closing
// ========================================
bool   input_tp_active_diff_close_enabled = false; // Scope: Master — L1 Enable TP for active diff close
int    input_tp_active_diff_close_points = 50;     // Scope: Master — L1 TP points threshold to activate diff close
bool   input_sl_active_diff_close_enabled = false; // Scope: Master — L1 Enable SL for active diff close
int    input_sl_active_diff_close_points = 30;     // Scope: Master — L1 SL points threshold to activate diff close

// ========================================
// TP/SL Active Diff Close Level-2 (Master only)
// Instant close — no averaging/stability, no zone check
// ========================================
bool   input_tp_active_diff_close_l2_enabled = false; // Scope: Master — L2 Enable TP for instant diff close
int    input_tp_active_diff_close_l2_points = 100;    // Scope: Master — L2 TP points threshold for instant diff close
bool   input_sl_active_diff_close_l2_enabled = false;  // Scope: Master — L2 Enable SL for instant diff close
int    input_sl_active_diff_close_l2_points = 100;     // Scope: Master — L2 SL points threshold for instant diff close

// ========================================
// TP Cut Level-3 (Master only)
// Immediate profit cut — closes all when avg PnL reaches threshold.
// Independent of L1/L2 diff close logic.
// ========================================
bool   input_tp_cut_l3_enabled = false; // Scope: Master — L3 Enable TP cut (immediate close on profit)
int    input_tp_cut_l3_points  = 2000;   // Scope: Master — L3 TP points threshold for immediate close (must be > 0)

// ========================================
// Trailing Loss Cut (Master only)
// Activates when PnL drops to trigger, then force-closes when PnL recovers by recovery_points.
// If PnL drops further by step_points, trailing level moves down.
// ========================================
bool   input_trailing_loss_enabled            = false;  // Scope: Master — enable trailing loss cut
int    input_trailing_loss_trigger_points      = -2000;  // Scope: Master — PnL trigger in points to activate (must be < 0, e.g. -500 points)
int    input_trailing_loss_recovery_points     = 500;    // Scope: Master — PnL recovery in points from trailing level to force close (must be > 0, e.g. 50 points)
int    input_trailing_loss_step_points         = -1000;  // Scope: Master — PnL step in points to move trailing level deeper (must be < 0, e.g. -100 points)

// -----------------------------
// Globals
// -----------------------------
string g_symbol;

// Auto-detected initial capital
double g_auto_initial_capital = 0.0;
bool g_auto_capital_detected = false;

// Cached slave balance (to avoid STALE flickering)
double g_cached_slave_balance = 0.0;
bool g_has_slave_balance = false;
// Cached slave equity (to avoid flicker when peer inactive)
double g_cached_slave_equity = 0.0;
bool g_has_slave_equity = false;
int    g_digits;
double g_point;
long   g_magic;
// Peer pricing granularity
int    g_peer_digits = -1;
double g_peer_point = 0.0;

double g_self_bid = 0.0, g_self_ask = 0.0;
double g_peer_bid = 0.0, g_peer_ask = 0.0;
ulong  g_self_quote_ms = 0, g_peer_quote_ms = 0;
ulong  g_peer_hb_ms = 0;
bool   g_peer_alive = false;

long   g_seq = 0;
string g_last_cmd_id = "";
datetime g_last_open_time = 0;
// Ack watchdog (slave acknowledgment tracking)
bool    g_waiting_slave_open_ack = false;
string  g_pending_open_cmd_id = "";
ulong   g_pending_open_created_ms = 0;
bool    g_rollback_initiated = false;
// Timestamp of latest slave ACK arrival after open
ulong   g_last_peer_open_ack_ms = 0;
// Pending order comment to carry pair_id (for potential broker comment usage)
string  g_pending_order_comment = "";
// Slave last-open tracking for robust local reconcile guard
ulong   g_slave_last_open_ms = 0;
string  g_slave_last_processed_cmd = "";

// Display state
int g_display_last_lines = 0;

// Cached master command snapshot for Slave display
bool   g_have_master_cmd = false;
string g_last_cmd_side = "";     // BUY/SELL of master
double g_last_cmd_lot_master = 0.0;
double g_last_cmd_lot_slave  = 0.0;
ulong  g_last_cmd_seen_ms = 0;
bool   g_have_master_th = false;
int    g_last_cmd_open_th = 0;
int    g_last_cmd_close_th = 0;
// Idempotency guards
string  g_last_processed_open_cmd_id = "";
string  g_last_processed_close_cmd_id = "";
// Latched open-threshold case. Rolls once per opportunity, not per tick.
bool    g_open_case_active = false;
bool    g_open_case_use_low = false;
bool    g_open_case_busy = false;
// Latched when both sides are open. Decides the close for this round.
bool    g_close_round_latched = false;
bool    g_close_round_is_loss = false;
double  g_close_round_open_edge = 0.0;
double  g_pending_open_edge_points = 0.0;
datetime g_open_cooldown_anchor = 0;
int      g_open_cooldown_rolled = 0;
datetime g_close_cooldown_anchor = 0;
int      g_close_cooldown_rolled = 0;
// Debug: hold open until user presses Close Now
bool    g_debug_hold_open = false;
// Close Only mode: prevent new orders but allow existing orders to close
bool    g_close_only_mode = false;
bool    g_scheduled_close_only_active = false;  // Current state of scheduled close only mode
// Cache for scheduled close only optimization
int     g_cached_start_minutes = -1;
int     g_cached_end_minutes = -1;
string  g_cached_start_time = "";
string  g_cached_end_time = "";
// Cache for weekend close-only optimization (Sat start -> Mon end)
int     g_cached_sat_start_minutes = -1;
int     g_cached_mon_end_minutes = -1;
string  g_cached_sat_start_time = "";
string  g_cached_mon_end_time = "";
// Reconcile timer
ulong  g_last_reconcile_ms = 0;
// Master reconcile grace period tracking
ulong  g_master_last_open_ms = 0;
string g_master_last_cmd = "";
// Master-provided dry-run settings (used by Slave)
bool   g_master_dry_enabled = false;
int    g_master_dry_mode = 0; // DryRunHandshakeMode
int    g_master_dry_delay_ms = 0;
int    g_master_dry_drop = 0;
int    g_master_dry_override_expire_ms = 0;
bool   g_master_dry_suppress_heartbeat = false;
// Master-provided guards/timeouts
int    g_master_max_spread_self = 0;
int    g_master_max_spread_peer = 0;
int    g_master_quotes_fresh_ms = 1000;
int    g_master_file_poll_ms = 20;
int    g_master_retry_on_requote = 1;
int    g_master_max_retries = 2;
int    g_master_cmd_expire_ms = 3000;
int    g_master_ack_timeout_ms = 2000;
int    g_master_heartbeat_timeout_ms = 3000;
int    g_master_reconcile_mode = (int)RECONCILE_CLOSE;
int    g_master_reconcile_interval_ms = 1000;
// Single-instance guard
bool   g_role_conflict = false;
ulong  g_open_grace_until_ms = 0;
int    g_reconcile_mismatch_streak = 0;
int    g_prev_self_pairs = 0;
int    g_prev_peer_pairs = 0;
// Logs housekeeping
ulong  g_last_log_cleanup_ms = 0;

// Log throttling system
ulong g_last_reconcile_emergency_log_ms = 0;
int g_reconcile_emergency_count = 0;
ulong g_last_slave_reconcile_emergency_log_ms = 0;
int g_slave_reconcile_emergency_count = 0;
bool g_last_peer_data_reliable = true;
ulong g_last_close_blocked_log_ms = 0;
int g_close_blocked_count = 0;
ulong g_last_heartbeat_fail_log_ms = 0;
int g_heartbeat_fail_count = 0;
ulong g_last_heartbeat_status_log_ms = 0;

// Heartbeat resilience system
int g_heartbeat_consecutive_fails = 0;
ulong g_last_successful_peer_read = 0;
int g_heartbeat_write_fail_count = 0;
ulong g_last_heartbeat_write_attempt = 0;
const int MAX_CONSECUTIVE_FAILS = 4;

// Peer status stability system (anti-flapping)
bool g_stable_peer_alive = false;
int g_peer_alive_stability_count = 0;
const int PEER_STABILITY_THRESHOLD = 15;

// Double buffering system for heartbeat files
int g_heartbeat_buffer_index = 0;

// Display stability system
bool g_display_peer_alive = false;
int g_display_stability_count = 0;
const int DISPLAY_STABILITY_THRESHOLD = 3;
// Account Authorization globals
bool   g_account_authorized = false;
datetime g_account_expires_at = 0;
double g_account_max_lots = 0.0;
ulong  g_last_auth_check_ms = 0;
string g_auth_error_message = "";
bool   g_auth_check_in_progress = false;

// ========================================
// API System Globals
// ========================================

// Authorization state (includes per-account config)
datetime g_api_auth_last_check_time = 0;
bool g_api_auth_valid = false;
datetime g_api_auth_expires = 0;
double g_api_auth_max_lots = 0.0;
int g_api_auth_open_cooldown = 0;     // Per-account cooldown (0 = use input default)
int g_api_auth_close_cooldown = 0;    // Per-account cooldown (0 = use input default)
string g_api_auth_min_version = "";   // Per-account min version (empty = no lock)
bool g_api_version_blocked = false;   // true if EA version is below minimum
string g_api_auth_error = "";
int g_api_auth_consecutive_failures = 0;
bool g_api_auth_hard_failure = false;
#define MAX_AUTH_TRANSIENT_RETRIES 10

// Signal state
datetime g_api_signal_last_fetch_time = 0;
string g_api_signal_current = "";                        // "BUY" or "SELL"
datetime g_api_signal_timestamp = 0;
double g_api_signal_confidence = 0.0;
bool g_api_signal_valid = false;
string g_api_signal_error = "";

// Signal change tracking
MasterSide g_api_signal_pending_side = SIDE_BUY;
bool g_api_signal_pending_change = false;
double g_api_signal_pending_confidence = 0.0;
bool g_api_signal_pending_logged = false;
string g_api_signal_last_logged_direction = "";

// Effective master side (can be changed by API signal or SIDE_AUTO, initialized from input_master_side)
MasterSide g_effective_master_side = SIDE_SELL;
bool g_auto_side_locked = false;
bool g_auto_ever_opened = false;

// ========================================
// TP/SL Active Diff Close State
// ========================================
bool g_diff_close_blocked_by_tp = false;
bool g_diff_close_blocked_by_sl = false;
bool g_diff_close_blocked_by_tp_l2 = false;
bool g_diff_close_blocked_by_sl_l2 = false;

// ========================================
// Trailing Loss Cut State
// ========================================
bool   g_trailing_loss_active = false;
double g_trailing_loss_level  = 0.0;

// Anchor time when both sides confirmed open (used for close cooldown)
datetime g_last_pair_both_open_time = 0;
// Master-provided new settings (for Slave consumption)
int    g_master_close_cooldown_seconds = 0;
double g_master_min_balance_master_usd = 0.0;
double g_master_min_balance_slave_usd = 0.0;

// -----------------------------
// In-memory cache: pair_id <-> ticket (current symbol/magic)
// -----------------------------
string g_cache_pair_ids[];
ulong  g_cache_tickets[];

// Dynamic open/close threshold (initial vs current)
#define OPEN_TH_UNSET -9999
int    g_open_threshold_initial = 0;
int    g_open_threshold_current = OPEN_TH_UNSET;

// Dynamic close threshold (initial vs current)
int    g_close_threshold_initial = 0;
int    g_close_threshold_current = OPEN_TH_UNSET;

#define NUMBER_UNSET -9999

int GetOpenThresholdPoints()
{
   int normal = (g_open_threshold_current != OPEN_TH_UNSET ? g_open_threshold_current : input_open_threshold_points);
   if(g_open_case_active && g_open_case_use_low)
   {
      int low = g_open_shave_threshold_points;
      if(low < 0) low = 0;
      if(low < normal) return low;
   }
   return normal;
}

void SetOpenThresholdPoints(const int new_threshold_points)
{
   g_open_threshold_current = new_threshold_points;
}

int GetCloseThresholdPoints()
{
   return (g_close_threshold_current != OPEN_TH_UNSET ? g_close_threshold_current : input_close_threshold_points);
}

void SetCloseThresholdPoints(const int new_threshold_points)
{
   g_close_threshold_current = new_threshold_points;
}

// Averaging state (EMA + optional Median pre-filter)
double g_ema_open = 0.0; bool g_ema_open_init = false;
double g_ema_close = 0.0; bool g_ema_close_init = false;
double g_med_buf_open[16]; int g_med_open_count = 0; int g_med_open_idx = 0;
double g_med_buf_close[16]; int g_med_close_count = 0; int g_med_close_idx = 0;

// Real confirm state machines
bool   g_open_pending = false; double g_open_snapshot_avg = 0.0; int g_open_ok_count = 0; ulong g_open_deadline_ms = 0;
bool   g_close_pending = false; double g_close_snapshot_avg = 0.0; int g_close_ok_count = 0; ulong g_close_deadline_ms = 0;

// Signal-level cooldown timestamps
ulong  g_last_avg_open_signal_ms = 0;
ulong  g_last_avg_close_signal_ms = 0;

// Raw stability state (alternative to averaging)
bool   g_raw_open_pending = false;
int    g_raw_open_stable_count = 0;
ulong  g_raw_open_start_ms = 0;

bool   g_raw_close_pending = false;
int    g_raw_close_stable_count = 0;
ulong  g_raw_close_start_ms = 0;

// Time-Gate state (DTG)
bool   g_tg_open_above    = false;
ulong  g_tg_open_start_ms = 0;
bool   g_tg_open_fired    = false;
bool   g_tg_close_above   = false;
ulong  g_tg_close_start_ms = 0;
bool   g_tg_close_fired   = false;

// DPM event record
struct DpmEvent
{
   datetime eventTime;
   bool     isOpen;
   int      level;
   string   masterSide;
   int      thresholdPts;
   double   snapPts;
   double   peakPts;
   ulong    durationMs;
   int      fired;
   int      signalMode;
   int      spreadMaster;
   int      spreadSlave;
   double   avgSnap;
};

// DPM per-level observation state (3 levels each side)
bool   g_dpm_open_above[3];
ulong  g_dpm_open_start_ms[3];
double g_dpm_open_peak[3];
double g_dpm_open_snap[3];
bool   g_dpm_open_fired[3];
bool   g_dpm_close_above[3];
ulong  g_dpm_close_start_ms[3];
double g_dpm_close_peak[3];
double g_dpm_close_snap[3];
bool   g_dpm_close_fired[3];

// DPM stats per level
int    g_dpm_open_evt_count[3];
ulong  g_dpm_open_evt_last_ms[3];
ulong  g_dpm_open_evt_min_ms[3];
ulong  g_dpm_open_evt_max_ms[3];
double g_dpm_open_evt_sum_ms[3];
int    g_dpm_close_evt_count[3];
ulong  g_dpm_close_evt_last_ms[3];
ulong  g_dpm_close_evt_min_ms[3];
ulong  g_dpm_close_evt_max_ms[3];
double g_dpm_close_evt_sum_ms[3];

// DPM ring buffer (50 most recent events)
DpmEvent g_dpm_ring[50];
int      g_dpm_ring_head  = 0;
int      g_dpm_ring_count = 0;

// DPM CSV deferred write
bool     g_dpm_csv_pending       = false;
string   g_dpm_csv_buffer        = "";
bool     g_dpm_csv_header_written = false;

// Zone Stability state (works with all modes)
bool   g_open_zone_stable = false;
int    g_open_positive_count = 0;
int    g_open_negative_count = 0;

bool   g_close_zone_stable = false;
int    g_close_positive_count = 0;
int    g_close_negative_count = 0;

bool DryEnabled()
{
   return (input_role==ROLE_MASTER) ? input_dry_run_enabled : g_master_dry_enabled;
}

string PathAccountStatusSelf()   { return PathChannelRoot() + ((input_role==ROLE_MASTER)? "account_master.csv":"account_slave.csv"); }
string PathAccountStatusPeer()   { return PathChannelRoot() + ((input_role==ROLE_MASTER)? "account_slave.csv":"account_master.csv"); }

int DryMode()
{
   return (input_role==ROLE_MASTER) ? (int)input_dry_run_handshake_mode : g_master_dry_mode;
}

int DryDelayMs()
{
   return (input_role==ROLE_MASTER) ? input_dry_run_inject_delay_ms : g_master_dry_delay_ms;
}

int DryOverrideExpireMs()
{
   return (input_role==ROLE_MASTER) ? input_dry_run_override_cmd_expire_ms : g_master_dry_override_expire_ms;
}

bool DrySuppressHeartbeat()
{
   return (input_role==ROLE_MASTER) ? input_dry_run_suppress_heartbeat : g_master_dry_suppress_heartbeat;
}

int EffectiveQuotesFreshMs() { return (input_role==ROLE_MASTER)? input_quotes_fresh_ms : g_master_quotes_fresh_ms; }
int EffectiveHeartbeatTimeoutMs() { return (input_role==ROLE_MASTER)? input_heartbeat_timeout_ms : g_master_heartbeat_timeout_ms; }

// -----------------------------
// Paths in Common Files
// -----------------------------
string PathChannelRoot() { return StringFormat("EAChannels\\channel_%s\\", input_channel_id); }
string PathChannelRootAbs()
{
   string base = TerminalInfoString(TERMINAL_COMMONDATA_PATH);
   string sep = DetectSep(base);
   return base + sep + "Files" + sep + "EAChannels" + sep + "channel_" + input_channel_id + sep;
}
string PathQuotesSelf()  { return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "quotes_master.csv" : "quotes_slave.csv"); }
string PathQuotesPeer()  { return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "quotes_slave.csv" : "quotes_master.csv"); }
string PathOpenCmd()     { return PathChannelRoot() + "open_cmd.csv"; }
string PathOpenAckSelf() { return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "open_ack_master.csv" : "open_ack_slave.csv"); }
string PathOpenAckPeer() { return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "open_ack_slave.csv" : "open_ack_master.csv"); }
string PathCloseCmd()    { return PathChannelRoot() + "close_cmd.csv"; }
string PathCloseAckSelf(){ return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "close_ack_master.csv" : "close_ack_slave.csv"); }
string PathCloseAckPeer(){ return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "close_ack_slave.csv" : "close_ack_master.csv"); }
string PathPositionsSelf(){ return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "positions_master.csv" : "positions_slave.csv"); }
string PathPositionsPeer(){ return PathChannelRoot() + ((input_role==ROLE_MASTER) ? "positions_slave.csv" : "positions_master.csv"); }
string PathHeartbeatSelf()
{ 
   string base = PathChannelRoot() + ((input_role==ROLE_MASTER) ? "heartbeat_master" : "heartbeat_slave");
   return base + "_" + IntegerToString(g_heartbeat_buffer_index) + ".csv";
}
string PathHeartbeatPeer()
{ 
   return PathHeartbeatPeerNewest();
}
string PathConfigMaster()  { return PathChannelRoot() + "config_master.csv"; }
string PathRoleLock()      { return PathChannelRoot() + ((input_role==ROLE_MASTER)? "lock_master.csv":"lock_slave.csv"); }
string PathPairMapSelf()   { return PathChannelRoot() + ((input_role==ROLE_MASTER)? "pair_map_master.csv":"pair_map_slave.csv"); }
string PathPairMapPeer()   { return PathChannelRoot() + ((input_role==ROLE_MASTER)? "pair_map_slave.csv":"pair_map_master.csv"); }

// -----------------------------
// Logs (daily append + retention)
// -----------------------------
string PathLogsDir() { return PathChannelRoot() + "logs\\"; }


string FormatDateYYYYMMDD(datetime t)
{
   MqlDateTime dt; TimeToStruct(t, dt);
   return StringFormat("%04d%02d%02d", dt.year, dt.mon, dt.day);
}


string PathDailyLogFile()
{
   MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
   return PathLogsDir() + StringFormat("log_%04d%02d%02d.csv", dt.year, dt.mon, dt.day);
}

bool LogsEnsureDir()
{
   return FolderCreate(StringFormat("EAChannels\\channel_%s\\logs", input_channel_id), FILE_COMMON);
}

int LogAppendLine(const string line)
{
   if(!input_enable_file_logs) return 0;
   LogsEnsureDir();
   string fp = PathDailyLogFile();
   int h = FileOpen(fp, FILE_READ|FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_COMMON);
   if(h == INVALID_HANDLE)
   {
      h = FileOpen(fp, FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_COMMON);
      if(h == INVALID_HANDLE) return GetLastError();
   }
   FileSeek(h, 0, SEEK_END);
   FileWriteString(h, line);
   FileClose(h);
   return 0;
}

string RoleName() { return (input_role==ROLE_MASTER)? "MASTER":"SLAVE"; }

void LogEvent(const string event, const string details)
{
   string logMsg = StringFormat("[%s/%s] %s: %s", RoleName(), input_channel_id, event, details);
   Print(logMsg);
   
   if(!input_enable_file_logs) return;
   string line = StringFormat("%I64u,%s,%s,%s,%s\n", NowMs(), RoleName(), input_channel_id, g_symbol, event + "," + details);
   LogAppendLine(line);
}

void LogsCleanupRetention()
{
   if(!input_enable_file_logs) return;
   if(input_log_retain_hours <= 0) return;
   if((NowMs() - g_last_log_cleanup_ms) < (ulong)60000*30) return; // every 30 minutes
   g_last_log_cleanup_ms = NowMs();
   // delete log files older than retain window
   for(int d=2; d<=31; ++d)
   {
      datetime t = (datetime)(TimeLocal() - (d*24*60*60));
      // skip within retain window
      if(d*24 <= input_log_retain_hours) continue;
      MqlDateTime dt; TimeToStruct(t, dt);
      string oldPath = PathLogsDir() + StringFormat("log_%04d%02d%02d.csv", dt.year, dt.mon, dt.day);
      FileDelete(oldPath, FILE_COMMON);
   }
}

int CacheFindIndexByPairId(const string pair_id)
{
  int n = ArraySize(g_cache_pair_ids);
  for(int i=0;i<n;i++){ if(g_cache_pair_ids[i]==pair_id) return i; }
  return -1;
}

int CacheFindIndexByTicket(const ulong ticket)
{
  int n = ArraySize(g_cache_tickets);
  for(int i=0;i<n;i++){ if(g_cache_tickets[i]==ticket) return i; }
  return -1;
}

void CacheUpsert(const string pair_id, const ulong ticket)
{
  int idx = CacheFindIndexByPairId(pair_id);
  if(idx>=0){ g_cache_tickets[idx] = ticket; return; }
  int n = ArraySize(g_cache_pair_ids); ArrayResize(g_cache_pair_ids, n+1); ArrayResize(g_cache_tickets, n+1);
  g_cache_pair_ids[n] = pair_id; g_cache_tickets[n] = ticket;
}

void CacheDeleteByPairId(const string pair_id)
{
  int idx = CacheFindIndexByPairId(pair_id); if(idx<0) return;
  int n = ArraySize(g_cache_pair_ids); int last = n-1;
  if(idx!=last){ g_cache_pair_ids[idx]=g_cache_pair_ids[last]; g_cache_tickets[idx]=g_cache_tickets[last]; }
  ArrayResize(g_cache_pair_ids, last); ArrayResize(g_cache_tickets, last);
}

void CacheClearAll(){ ArrayResize(g_cache_pair_ids, 0); ArrayResize(g_cache_tickets, 0); }

void CacheCompactCurrentPositions()
{
  // Keep only entries that still have an open position for this symbol/magic
  bool keep[]; int n = ArraySize(g_cache_pair_ids); ArrayResize(keep, n);
  for(int i=0;i<n;i++) keep[i]=false;
  for(int i=PositionsTotal()-1; i>=0; --i)
  {
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((string)PositionGetString(POSITION_SYMBOL) != g_symbol) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != g_magic) continue;
    int idx = CacheFindIndexByTicket(ticket); if(idx>=0) keep[idx]=true;
  }
  // Rebuild compacted arrays without direct assignment
  string np[]; ulong nt[]; int k=0; ArrayResize(np, 0); ArrayResize(nt, 0);
  for(int i=0;i<n;i++)
  {
    if(keep[i])
    {
      ArrayResize(np, k+1); ArrayResize(nt, k+1);
      np[k]=g_cache_pair_ids[i]; nt[k]=g_cache_tickets[i];
      k++;
    }
  }
  ArrayResize(g_cache_pair_ids, 0); ArrayResize(g_cache_tickets, 0);
  int m = ArraySize(np);
  ArrayResize(g_cache_pair_ids, m); ArrayResize(g_cache_tickets, m);
  for(int i=0;i<m;i++) { g_cache_pair_ids[i]=np[i]; g_cache_tickets[i]=nt[i]; }
}

// Upsert pair_id->ticket into our map file (append or update in-place)
void PairMapSelfUpsert(const string pair_id, const ulong ticket)
{
  string existing; string out=""; bool replaced=false;
  if(FileReadAll(PathPairMapSelf(), existing))
  {
    string lines[]; int ln=StringSplit(TrimAll(existing), '\n', lines);
    for(int i=0;i<ln;i++)
    {
      string row = TrimAll(lines[i]); if(StringLen(row)==0) continue;
      string cols[]; int cn=StringSplit(row, ',', cols);
      if(cn>=2 && cols[0]==pair_id)
      {
        out += StringFormat("%s,%I64d\n", pair_id, (long)ticket);
        replaced=true;
      }
      else
      {
        out += row + "\n";
      }
    }
  }
  if(!replaced) out += StringFormat("%s,%I64d\n", pair_id, (long)ticket);
  FileWriteAllAtomic(PathPairMapSelf(), out);
}

void PairMapSelfDeleteByPairId(const string pair_id)
{
  string existing; string out="";
  if(FileReadAll(PathPairMapSelf(), existing))
  {
    string lines[]; int ln = StringSplit(TrimAll(existing), '\n', lines);
    for(int i=0;i<ln;i++)
    {
      string row = TrimAll(lines[i]); if(StringLen(row)==0) continue;
      string cols[]; int cn = StringSplit(row, ',', cols);
      if(cn>=2 && cols[0]==pair_id) continue; // skip this pair_id
      out += row + "\n";
    }
    FileWriteAllAtomic(PathPairMapSelf(), out);
  }
}

void PairMapSelfClearAll()
{
  FileWriteAllAtomic(PathPairMapSelf(), "");
}

// Remove stale map rows whose tickets are no longer open
void CompactPairMapSelf()
{
  // Build set of open tickets for this symbol/magic
  string openSet = ",";
  for(int i=PositionsTotal()-1; i>=0; --i)
  {
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((string)PositionGetString(POSITION_SYMBOL) != g_symbol) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != g_magic) continue;
    openSet += IntegerToString((long)ticket) + ",";
  }
  string mapC; if(!FileReadAll(PathPairMapSelf(), mapC)) return;
  string ml[]; int mn = StringSplit(TrimAll(mapC), '\n', ml);
  string seen = ","; string outRev="";
  for(int i=mn-1;i>=0; --i)
  {
    string row = TrimAll(ml[i]); if(StringLen(row)==0) continue;
    string cols[]; int cn = StringSplit(row, ',', cols); if(cn<2) continue;
    string pid = cols[0]; string tStr = cols[1];
    if(StringFind(openSet, ","+tStr+",") < 0) continue; // keep only open tickets
    if(StringFind(seen, ","+pid+",") >= 0) continue; // keep last occurrence per pair_id
    seen += pid + ",";
    outRev = row + "\n" + outRev;
  }
  string current = TrimAll(mapC);
  string next = TrimAll(outRev);
  if(current == next) return; // no changes, avoid rewrite
  FileWriteAllAtomic(PathPairMapSelf(), outRev);
}

// Rebuild mapping file strictly from current open positions and in-memory cache
void RebuildPairMapSelfFromCache()
{
  string existing; string lines[]; int ln = 0;
  if(FileReadAll(PathPairMapSelf(), existing)) ln = StringSplit(TrimAll(existing), '\n', lines);
  // collect entries
  string pids[]; ulong tks[]; int cnt=0; ArrayResize(pids,0); ArrayResize(tks,0);
  for(int i=PositionsTotal()-1; i>=0; --i)
  {
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((string)PositionGetString(POSITION_SYMBOL) != g_symbol) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != g_magic) continue;
    string pid = "";
    int cidx = CacheFindIndexByTicket(ticket); if(cidx>=0) pid = g_cache_pair_ids[cidx];
    if(pid=="")
    {
      for(int k=0;k<ln;k++)
      {
        string cols[]; int cn = StringSplit(TrimAll(lines[k]), ',', cols);
        if(cn>=2){ if((ulong)StringToInteger(cols[1])==ticket){ pid=cols[0]; break; } }
      }
    }
    if(pid=="" || pid=="N/A") continue;
    ArrayResize(pids, cnt+1); ArrayResize(tks, cnt+1); pids[cnt]=pid; tks[cnt]=ticket; cnt++;
  }
  // sort by ticket asc for deterministic order
  for(int i=0;i<cnt;i++)
  {
    int minIdx=i; for(int j=i+1;j<cnt;j++){ if(tks[j] < tks[minIdx]) minIdx=j; }
    if(minIdx!=i){ ulong tt=tks[i]; tks[i]=tks[minIdx]; tks[minIdx]=tt; string tp=pids[i]; pids[i]=pids[minIdx]; pids[minIdx]=tp; }
  }
  string out=""; for(int i=0;i<cnt;i++){ out += StringFormat("%s,%I64d\n", pids[i], (long)tks[i]); }
  if(TrimAll(existing) == TrimAll(out)) return; // no changes
  FileWriteAllAtomic(PathPairMapSelf(), out);
}

// -----------------------------
// Utils
// -----------------------------
ulong NowMs() { return (ulong)TimeLocal()*1000 + (ulong)GetTickCount64()%1000; }

string DetectSep(const string base) { return (StringFind(base, "\\")>=0) ? "\\" : "/"; }

bool FolderEnsure()
{
   // Ensure Common\Files directories exist for shared IO
   bool ok1 = FolderCreate("EAChannels", FILE_COMMON);
   bool ok2 = FolderCreate(StringFormat("EAChannels\\channel_%s", input_channel_id), FILE_COMMON);
   return (ok1 && ok2);
}

int FileWriteAll(const string relPath, const string content)
{
   int h = FileOpen(relPath, FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_COMMON);
   if(h == INVALID_HANDLE) return GetLastError();
   FileWriteString(h, content);
   FileClose(h);
   return 0;
}

int FileWriteAllAtomic(const string relPath, const string content)
{
   string tmp = relPath + ".tmp";
   int h = FileOpen(tmp, FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_COMMON|FILE_SHARE_READ);
   if(h == INVALID_HANDLE) return GetLastError();
   FileWriteString(h, content);
   FileFlush(h);  // Force OS to write immediately
   FileClose(h);
   bool mv = FileMove(tmp, FILE_COMMON, relPath, FILE_COMMON);
   if(!mv) 
   {
      int err = FileWriteAll(relPath, content);
      FileDelete(tmp, FILE_COMMON);  // ลบไฟล์ .tmp หากย้ายไม่สำเร็จ
      return err;
   }
   return 0;
}
bool FileReadAll(const string relPath, string &out)
{
   out = "";
   int h = FileOpen(relPath, FILE_READ|FILE_TXT|FILE_ANSI|FILE_COMMON|FILE_SHARE_READ|FILE_SHARE_WRITE);
   if(h == INVALID_HANDLE) return false;
   int size = (int)FileSize(h);
   out = FileReadString(h, size);
   FileClose(h);
   return true;
}

// Parse heartbeat timestamp from file content
ulong ParseHeartbeatTimestamp(const string content)
{
   string trimmed = TrimAll(content);
   if(StringLen(trimmed) == 0) return 0;
   
   string parts[];
   int n = StringSplit(trimmed, ',', parts);
   if(n < 1) return 0;
   
   ulong ts = (ulong)StringToDouble(parts[0]);
   
   // Validate timestamp range (year 2001-2286)
   if(ts < 1000000000000 || ts > 9999999999999) return 0;
   
   return ts;
}

// Get newest heartbeat file from peer's double buffer
string PathHeartbeatPeerNewest()
{
   string base = PathChannelRoot() + ((input_role==ROLE_MASTER) ? "heartbeat_slave" : "heartbeat_master");
   string file0 = base + "_0.csv";
   string file1 = base + "_1.csv";
   
   string content0, content1;
   bool ok0 = FileReadAll(file0, content0);
   bool ok1 = FileReadAll(file1, content1);
   
   // Validate that files have sufficient content (not empty or incomplete)
   bool valid0 = ok0 && StringLen(TrimAll(content0)) > 10;
   bool valid1 = ok1 && StringLen(TrimAll(content1)) > 10;
   
   if(!valid0 && !valid1) return "";
   if(!valid0) return file1;
   if(!valid1) return file0;
   
   ulong ts0 = ParseHeartbeatTimestamp(content0);
   ulong ts1 = ParseHeartbeatTimestamp(content1);
   
   // Check timestamp validity
   bool ts0_valid = (ts0 > 1000000000000 && ts0 < 9999999999999);
   bool ts1_valid = (ts1 > 1000000000000 && ts1 < 9999999999999);
   
   if(!ts0_valid && !ts1_valid) {
      // Both timestamps invalid, use file with longer content
      return (StringLen(content0) > StringLen(content1)) ? file0 : file1;
   }
   
   if(!ts0_valid) return file1;
   if(!ts1_valid) return file0;
   
   // Check timestamp age (avoid using stale files > 30 seconds)
   ulong now = NowMs();
   ulong age0 = (now > ts0) ? (now - ts0) : 999999;
   ulong age1 = (now > ts1) ? (now - ts1) : 999999;
   
   // If one file is stale (>30s) and other is fresh, prefer fresh
   if(age0 > 30000 && age1 <= 30000) return file1;
   if(age1 > 30000 && age0 <= 30000) return file0;
   
   // Normal case: return newest timestamp
   return (ts0 > ts1) ? file0 : file1;
}

string NodeId()
{
   return StringFormat("%I64d_%I64d_%s", (long)AccountInfoInteger(ACCOUNT_LOGIN), (long)g_magic, g_symbol);
}

bool ReadRoleLock(string &owner, ulong &ts)
{
   string s; if(!FileReadAll(PathRoleLock(), s)) return false;
   int p = StringFind(s, ","); if(p<0) return false;
   owner = StringSubstr(s, 0, p);
   ts = (ulong)StringToInteger(StringSubstr(s, p+1));
   return true;
}

void WriteRoleLock()
{
   string line = StringFormat("%s,%I64u\n", NodeId(), NowMs());
   FileWriteAllAtomic(PathRoleLock(), line);
}

bool AcquireRoleLock()
{
   string owner; ulong ts=0;
   if(ReadRoleLock(owner, ts))
   {
      if((NowMs() - ts) <= (ulong)EffectiveHeartbeatTimeoutMs()*2) return false;
   }
   WriteRoleLock();
   return true;
}

// Helper: trim both sides (MQL5 has StringTrimLeft/Right)
string TrimAll(const string src)
{
   string t = src;
   StringTrimLeft(t);
   StringTrimRight(t);
   return t;
}

int SpreadPointsSelf()
{
   return (int)MathRound(MathMax(0.0, (g_self_ask - g_self_bid) / g_point));
}

// Helper function to get file age from content timestamp
ulong GetFileAgeFromContent(const string file_path)
{
   string content;
   if(!FileReadAll(file_path, content)) return 999999; // ไฟล์อ่านไม่ได้
   
   // สำหรับ heartbeat file: timestamp อยู่ field แรก
   int comma_pos = StringFind(content, ",");
   if(comma_pos < 0) return 999999;
   
   string timestamp_str = StringSubstr(content, 0, comma_pos);
   ulong file_timestamp = (ulong)StringToDouble(timestamp_str);
   
   if(file_timestamp == 0) return 999999;
   
   ulong now = NowMs();
   return (now > file_timestamp) ? (now - file_timestamp) : 0;
}

// Parse time string in HH:mm format to minutes since midnight
int ParseTimeToMinutes(const string timeStr)
{
   int colonPos = StringFind(timeStr, ":");
   if(colonPos < 0 || colonPos >= StringLen(timeStr) - 1) return -1;
   
   string hourStr = StringSubstr(timeStr, 0, colonPos);
   string minStr = StringSubstr(timeStr, colonPos + 1);
   
   int hour = (int)StringToInteger(hourStr);
   int minute = (int)StringToInteger(minStr);
   
   if(hour < 0 || hour > 23 || minute < 0 || minute > 59) return -1;
   
   return hour * 60 + minute;
}

int OpenThresholdBase()
{
   return (g_open_threshold_current != OPEN_TH_UNSET ? g_open_threshold_current : input_open_threshold_points);
}

int CloseThresholdBase()
{
   return (g_close_threshold_current != OPEN_TH_UNSET ? g_close_threshold_current : input_close_threshold_points);
}

bool PercentHit(const int percent)
{
   if(percent <= 0) return false;
   if(percent >= 100) return true;
   return (MathRand() % 100) < percent;
}

void ResetOpenCasePending()
{
   g_open_pending = false;
   g_open_ok_count = 0;
   g_raw_open_pending = false;
   g_raw_open_stable_count = 0;
   g_tg_open_above = false;
}

double OpenCaseDiff()
{
   if(input_master_side == SIDE_AUTO && !g_auto_side_locked)
      return MathMax(DiffOpenPointsFor(true), DiffOpenPointsFor(false));
   return DiffOpenPoints();
}

// Roll the open threshold once per spike. A new roll starts after the book is flat again.
void UpdateOpenThresholdCase()
{
   if(input_role != ROLE_MASTER)
      return;

   bool busy = (g_waiting_slave_open_ack || CountOpenPairs() > 0);
   if(busy)
   {
      g_open_case_busy = true;
      return;
   }
   if(g_open_case_busy)
   {
      g_open_case_busy = false;
      g_open_case_active = false;
      g_open_case_use_low = false;
      ResetOpenCasePending();
      ClearCloseRound();
   }

   int normal = OpenThresholdBase();
   int low = g_open_shave_threshold_points;
   if(low < 0) low = 0;
   if(low > normal) low = normal;

   double diff = OpenCaseDiff();
   if(!g_open_case_active)
   {
      if(diff >= (double)low)
      {
         g_open_case_active = true;
         g_open_case_use_low = PercentHit(g_open_low_threshold_percent);
         ResetOpenCasePending();
         LogEvent("OPEN_THRESHOLD_CASE", StringFormat("low=%s;threshold=%d;normal=%d;diff=%.1f;percent=%d",
            (g_open_case_use_low ? "true" : "false"),
            (g_open_case_use_low ? low : normal),
            normal, diff, g_open_low_threshold_percent));
      }
      return;
   }

   if(diff < (double)low)
   {
      g_open_case_active = false;
      g_open_case_use_low = false;
      ResetOpenCasePending();
      LogEvent("OPEN_THRESHOLD_CASE_RESET", StringFormat("diff=%.1f;low=%d", diff, low));
   }
}

void ArmCloseRound()
{
   if(g_close_round_latched)
      return;
   double edge = g_pending_open_edge_points;
   if(edge < 0.0) edge = 0.0;
   g_close_round_latched = true;
   g_close_round_open_edge = edge;
   g_close_round_is_loss = PercentHit(g_close_loss_round_percent);
   LogEvent("CLOSE_ROUND_ARMED", StringFormat("loss=%s;edge=%.1f;loss_percent=%d;round_percent=%d",
      (g_close_round_is_loss ? "true" : "false"),
      edge, g_close_loss_percent_of_edge, g_close_loss_round_percent));
}

void ClearCloseRound()
{
   g_close_round_latched = false;
   g_close_round_is_loss = false;
   g_close_round_open_edge = 0.0;
}

// Check and trigger force close at the configured time (Master only)
void MaybeForceCloseByTime()
{
   if(!(input_role==ROLE_MASTER)) return;
   bool eff_force_close_time_enabled = input_force_close_time_enabled;
   if(IsSaturday())
   {
      eff_force_close_time_enabled = true;
   }
   else if(input_trading_positive_swap)
   {
      eff_force_close_time_enabled = false;
   }
   if(!eff_force_close_time_enabled) return;
   // Do not interfere with Saturday quiet window policy
   if(IsInSaturdayQuietWindow()) return;
   // Require there is something to close
   if(CountOpenPairs() <= 0) return;
   // Parse target time once and cache it
   static int target_minutes = -2; // -2 = uninitialized; -1 = invalid
   static string cached_time = "";
   if(cached_time != input_force_close_time)
   {
      cached_time = input_force_close_time;
      target_minutes = ParseTimeToMinutes(cached_time);
   }
   if(target_minutes < 0) return;
   // Compute current local minutes and detect day change
   static int last_day_of_year = -1;
   static bool fired_today = false;
   MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
   int minutes_now = dt.hour * 60 + dt.min;
   int day_of_year = dt.day_of_year; // resets everyday
   if(day_of_year != last_day_of_year)
   {
      last_day_of_year = day_of_year;
      fired_today = false;
   }
   // Fire once per day when within the exact minute window
   if(!fired_today && minutes_now == target_minutes)
   {
      // Generate id up-front; emit cmd only after local close success (except DRY fake-ack)
      string cmd_id = NewCmdId();
      ulong created_ms = NowMs();
      int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0) ? DryOverrideExpireMs() : input_cmd_expire_ms;
      if(expire_ms <= 0) expire_ms = 60000;
      LogEvent("CLOSE_TRIGGER", StringFormat("source=FORCE_TIME;time=%s", cached_time));
      if(DryEnabled())
      {
         if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
         {
            string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
            FileWriteAllAtomic(PathCloseCmd(), line);
            string ackSelf = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0);
            FileWriteAll(PathCloseAckSelf(), ackSelf);
         }
      }
      else
      {
         bool ok = CloseAllByMagic();
         string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError());
         FileWriteAll(PathCloseAckSelf(), ack);
         if(ok)
         {
            string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
            FileWriteAllAtomic(PathCloseCmd(), line);
         }
         else
         {
            LogEvent("CLOSE_LOCAL_FAIL", StringFormat("reason=FORCE_CLOSE_BY_TIME;err=%d", (int)GetLastError()));
         }
      }
       fired_today = true;
   }
}

// Auto-open on Thursday at configured time when Positive Swap mode is enabled (Master only)
void MaybeOpenSwapThursday()
{
   if(!(input_role==ROLE_MASTER)) return;
   if(!input_trading_positive_swap) return;
   // Skip if any position is open
   if(CountOpenPairs() > 0) return;

   // Parse and cache target minutes
   static int target_minutes = -2; // -2=uninitialized; -1=invalid
   static string cached_time = "";
   if(cached_time != input_swap_thursday_open_time)
   {
      cached_time = input_swap_thursday_open_time;
      target_minutes = ParseTimeToMinutes(cached_time);
   }
   if(target_minutes < 0) return;

   // Fire once per day at exact minute on Thursday (MT5: 0=Sunday ... 6=Saturday)
   static int last_day_of_year = -1;
   static bool fired_today = false;
   MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
   int minutes_now = dt.hour*60 + dt.min;
   int day_of_year = dt.day_of_year;
   if(day_of_year != last_day_of_year)
   {
      last_day_of_year = day_of_year;
      fired_today = false;
   }
   if(dt.day_of_week != 4) return; // only Thursday

   if(!fired_today && minutes_now == target_minutes)
   {
      LogEvent("OPEN_TRIGGER", StringFormat("source=THURSDAY_SWAP_SCHEDULE;time=%s;lots=%.2f", cached_time, input_swap_trading_lots));
      MasterOpenNowWithLots(input_swap_trading_lots);
      fired_today = true;
   }
}

// Check if current time is within scheduled close only period
bool IsInScheduledCloseOnlyPeriod()
{
   // Centralized control: effective flag
   bool eff_scheduled_close_only_enabled = input_scheduled_close_only_enabled;
   if(input_trading_positive_swap)
   {
      eff_scheduled_close_only_enabled = false;
   }
   else
   {
      eff_scheduled_close_only_enabled = true;
   }
   if(!eff_scheduled_close_only_enabled) return false;
   if(!(input_role==ROLE_MASTER)) return false;
   
   int startMinutes = ParseTimeToMinutes(input_close_only_start_time);
   int endMinutes = ParseTimeToMinutes(input_close_only_end_time);
   
   if(startMinutes < 0 || endMinutes < 0) return false;
   
   MqlDateTime dt;
   TimeToStruct(TimeLocal(), dt);
   int currentMinutes = dt.hour * 60 + dt.min;
   
   if(startMinutes == endMinutes) return false; // Invalid: same start and end time
   
   if(startMinutes < endMinutes)
   {
      // Same day: e.g., 08:00 - 17:00
      return (currentMinutes >= startMinutes && currentMinutes < endMinutes);
   }
   else
   {
      // Cross midnight: e.g., 23:00 - 08:00
      return (currentMinutes >= startMinutes || currentMinutes < endMinutes);
   }
}

// Apply scheduled close threshold changes based on TimeLocal and configured schedule
void ApplyCloseThresholdSchedule()
{
   if(!(input_role==ROLE_MASTER)) return;
   bool eff_close_th_schedule_enabled = input_close_th_schedule_enabled;
   if(input_trading_positive_swap)
   {
      eff_close_th_schedule_enabled = false;
   }
   else
   {
      eff_close_th_schedule_enabled = true;
   }
   if(!eff_close_th_schedule_enabled)
   {
      // Positive swap override: enforce close_th during 03:00-05:30 local, non-Saturday
      if(input_trading_positive_swap)
      {
         MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
         if(dt.day_of_week != 6) // not Saturday
         {
            int nowMin = dt.hour*60 + dt.min;
            int startMin = 3*60;    // 03:00
            int endMin   = 5*60+30; // 05:30
            if(nowMin >= startMin && nowMin < endMin)
            {
               if(g_close_threshold_current != input_pswap_close_th_points)
               {
                  SetCloseThresholdPoints(input_pswap_close_th_points);
               }
               return;
            }
            else
            {
               if(g_close_threshold_current != input_close_threshold_points)
               {
                  SetCloseThresholdPoints(input_close_threshold_points);
               }
               return;
            }
         }
      }
      return;
   }
   // Build arrays of minutes and values
   int times[6]; int values[6];
   times[0]=ParseTimeToMinutes(input_close_th_time1); values[0]=input_close_th_value1;
   times[1]=ParseTimeToMinutes(input_close_th_time2); values[1]=input_close_th_value2;
   times[2]=ParseTimeToMinutes(input_close_th_time3); values[2]=input_close_th_value3;
   times[3]=ParseTimeToMinutes(input_close_th_time4); values[3]=input_close_th_value4;
   times[4]=ParseTimeToMinutes(input_close_th_time5); values[4]=input_close_threshold_points;
   times[5]=ParseTimeToMinutes(input_close_th_time6); values[5]=NUMBER_UNSET;

   // Current local time in minutes
   MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
   int nowMin = dt.hour*60 + dt.min;

   // Pick the latest schedule slot whose time <= nowMin
   bool found=false; int pickVal=0; int best=-1;
   for(int i=0;i<6;i++)
   {
      if(times[i] < 0) continue; // skip invalid/empty
      if(times[i] <= nowMin)
      {
         if(times[i] > best){ best = times[i]; pickVal = values[i]; found=true; }
      }
   }
   
   // Handle time6 special case: stop processing after time6 until next day
   if(found && pickVal == NUMBER_UNSET)
   {
      // time6 reached: no more SetCloseThresholdPoints until next time1
      return;
   }
   
   if(found)
   {
      // Apply new dynamic close threshold
      if(g_close_threshold_current != pickVal && pickVal != NUMBER_UNSET)
      {
         SetCloseThresholdPoints(pickVal);
      }
   }
}

// Update scheduled close only mode state (optimized with caching)
void UpdateScheduledCloseOnlyMode()
{
   if(!(input_role==ROLE_MASTER)) return;
   // Centralized control: override feature flags based on input_trading_positive_swap
   bool eff_scheduled_close_only_enabled = input_scheduled_close_only_enabled;
   bool eff_sat_close_only_enabled = input_sat_close_only_enabled;
   if(input_trading_positive_swap)
   {
      eff_scheduled_close_only_enabled = false;
      eff_sat_close_only_enabled = true;
   }
   else
   {
      eff_scheduled_close_only_enabled = true;
      eff_sat_close_only_enabled = true;
   }
   if(!eff_scheduled_close_only_enabled && !eff_sat_close_only_enabled) return;
   
   // Update caches for general schedule
   if(eff_scheduled_close_only_enabled)
   {
      if(g_cached_start_time != input_close_only_start_time || g_cached_end_time != input_close_only_end_time)
      {
         g_cached_start_time = input_close_only_start_time;
         g_cached_end_time = input_close_only_end_time;
         g_cached_start_minutes = ParseTimeToMinutes(input_close_only_start_time);
         g_cached_end_minutes = ParseTimeToMinutes(input_close_only_end_time);
      }
   }
   // Update caches for weekend schedule (Sat start -> Mon end)
   if(eff_sat_close_only_enabled)
   {
      if(g_cached_sat_start_time != input_sat_close_only_start_time || g_cached_mon_end_time != input_mon_close_only_end_time)
      {
         g_cached_sat_start_time = input_sat_close_only_start_time;
         g_cached_mon_end_time = input_mon_close_only_end_time;
         g_cached_sat_start_minutes = ParseTimeToMinutes(input_sat_close_only_start_time);
         g_cached_mon_end_minutes = ParseTimeToMinutes(input_mon_close_only_end_time);
      }
   }
   
   // Use cached values
   MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
   int currentMinutes = dt.hour * 60 + dt.min;
   bool wasActive = g_scheduled_close_only_active;
   
   bool generalActive = false;
   if(eff_scheduled_close_only_enabled && g_cached_start_minutes >= 0 && g_cached_end_minutes >= 0)
   {
      if(g_cached_start_minutes == g_cached_end_minutes) generalActive = false;
      else if(g_cached_start_minutes < g_cached_end_minutes)
         generalActive = (currentMinutes >= g_cached_start_minutes && currentMinutes < g_cached_end_minutes);
      else
         generalActive = (currentMinutes >= g_cached_start_minutes || currentMinutes < g_cached_end_minutes);
   }
   // Weekend active window: from Saturday start time through all Sunday until Monday end time
   bool weekendActive = false;
   if(eff_sat_close_only_enabled && g_cached_sat_start_minutes >= 0 && g_cached_mon_end_minutes >= 0)
   {
      int dow = dt.day_of_week; // 1=Monday ... 7=Sunday in MQL5? Using MqlDateTime: 0=Sunday..6=Saturday (same as MT4)
      if(dow == 6)
      {
         // Saturday: active from start time onward
         if(g_cached_sat_start_minutes == g_cached_mon_end_minutes) weekendActive = false;
         else weekendActive = (currentMinutes >= g_cached_sat_start_minutes);
      }
      else if(dow == 0)
      {
         // Sunday: always active
         weekendActive = true;
      }
      else if(dow == 1)
      {
         // Monday: active until end time
         if(g_cached_sat_start_minutes == g_cached_mon_end_minutes) weekendActive = false;
         else weekendActive = (currentMinutes < g_cached_mon_end_minutes);
      }
   }
   
   g_scheduled_close_only_active = (generalActive || weekendActive);
   if(g_scheduled_close_only_active) g_close_only_mode = true; else {
      int graceMin = 5;
      bool inGraceGeneral=false, inGraceWeekend=false;
      if(eff_scheduled_close_only_enabled && g_cached_start_minutes >= 0 && g_cached_end_minutes >= 0)
      {
         int endPlus = (g_cached_end_minutes + graceMin) % 1440;
         if(g_cached_start_minutes < g_cached_end_minutes)
            inGraceGeneral = (currentMinutes >= g_cached_end_minutes && currentMinutes < (g_cached_end_minutes + graceMin));
         else if(g_cached_start_minutes > g_cached_end_minutes)
            inGraceGeneral = (currentMinutes >= g_cached_end_minutes || currentMinutes < endPlus);
      }
      // Grace: after Monday end time only
      if(eff_sat_close_only_enabled && dt.day_of_week == 1 && g_cached_mon_end_minutes >= 0)
      {
         int endPlusM = (g_cached_mon_end_minutes + graceMin) % 1440;
         inGraceWeekend = (currentMinutes >= g_cached_mon_end_minutes && currentMinutes < endPlusM);
      }
      if(inGraceGeneral || inGraceWeekend)
      {
         g_close_only_mode = false;
      }
   }
   
   if(wasActive != g_scheduled_close_only_active)
   {
      LogEvent("SCHEDULED_CLOSE_ONLY", StringFormat("active=%s;general=%s-%s;weekend=%s-%s;current=%02d:%02d;mode=%s", 
               g_scheduled_close_only_active ? "true" : "false",
               input_close_only_start_time, input_close_only_end_time,
               input_sat_close_only_start_time, input_mon_close_only_end_time,
               dt.hour, dt.min, g_close_only_mode ? "ON" : "OFF"));
   }
}

// Check if user can manually toggle close only mode (not during scheduled period)
bool CanUserToggleCloseOnly()
{
   if(NewsCalIsBlocking()) return false;
   if(!input_scheduled_close_only_enabled && !input_sat_close_only_enabled) return true;
   return !g_scheduled_close_only_active;
}

bool IsMasterSideBuyEffective()
{
   if(input_role==ROLE_MASTER) return (g_effective_master_side==SIDE_BUY);
   if(g_have_master_cmd || g_have_master_th || g_last_cmd_seen_ms>0)
      return (g_last_cmd_side=="BUY");
   return (g_effective_master_side==SIDE_BUY);
}

void GetMasterSlaveQuotes(double &m_bid, double &m_ask, double &s_bid, double &s_ask)
{
   if(input_role==ROLE_MASTER)
   {
      m_bid=g_self_bid; m_ask=g_self_ask; s_bid=g_peer_bid; s_ask=g_peer_ask;
   }
   else
   {
      m_bid=g_peer_bid; m_ask=g_peer_ask; s_bid=g_self_bid; s_ask=g_self_ask;
   }
}

// -----------------------------
// Trading helpers (MT5)
// -----------------------------
bool LotsExceedMax(const double lots)
{
   return (g_max_lots > 0.0 && lots > g_max_lots);
}

bool PlaceOrder(const bool isBuy, const double lots, ulong &ticket_out, double &price_out)
{
   ticket_out = 0;
   price_out = 0.0;
   if(LotsExceedMax(lots))
   {
      Print(INTERNAL_BROKER_ERROR);
      return false;
   }
   const double volume = lots;
   MqlTradeRequest req; MqlTradeResult res; ZeroMemory(req); ZeroMemory(res);
   req.action = TRADE_ACTION_DEAL;
   req.symbol = g_symbol;
   req.deviation = input_slippage_points;
   req.magic = g_magic;
   req.volume = volume;
   req.comment = "";
   // Set filling/time modes compatible with the symbol to avoid "Unsupported filling mode"
   int fillingFlags = (int)SymbolInfoInteger(g_symbol, SYMBOL_FILLING_MODE);
   if((fillingFlags & SYMBOL_FILLING_FOK) != 0) req.type_filling = ORDER_FILLING_FOK;
   else if((fillingFlags & SYMBOL_FILLING_IOC) != 0) req.type_filling = ORDER_FILLING_IOC;
   else req.type_filling = ORDER_FILLING_RETURN;
   req.type_time = ORDER_TIME_GTC;
   if(isBuy)
   {
      req.type = ORDER_TYPE_BUY;
      req.price = SymbolInfoDouble(g_symbol, SYMBOL_ASK);
   }
   else
   {
      req.type = ORDER_TYPE_SELL;
      req.price = SymbolInfoDouble(g_symbol, SYMBOL_BID);
   }
   bool ok = OrderSend(req, res);
   if(ok) { ticket_out = res.order; price_out = req.price; }
   return ok;
}

bool CloseAllByMagic()
{
  bool ok = true;
  for(int i=PositionsTotal()-1; i>=0; --i)
  {
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((string)PositionGetString(POSITION_SYMBOL) != g_symbol) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != g_magic) continue;
    long type = PositionGetInteger(POSITION_TYPE);
    double volume = PositionGetDouble(POSITION_VOLUME);
    MqlTradeRequest req; MqlTradeResult res; ZeroMemory(req); ZeroMemory(res);
    req.action = TRADE_ACTION_DEAL;
    req.symbol = g_symbol;
    req.volume = volume;
    req.magic = g_magic;
    req.deviation = input_slippage_points;
    int fillingFlags2 = (int)SymbolInfoInteger(g_symbol, SYMBOL_FILLING_MODE);
    if((fillingFlags2 & SYMBOL_FILLING_FOK) != 0) req.type_filling = ORDER_FILLING_FOK;
    else if((fillingFlags2 & SYMBOL_FILLING_IOC) != 0) req.type_filling = ORDER_FILLING_IOC;
    else req.type_filling = ORDER_FILLING_RETURN;
    req.type_time = ORDER_TIME_GTC;
    req.position = ticket;
    if(type == POSITION_TYPE_BUY) { req.type = ORDER_TYPE_SELL; req.price = SymbolInfoDouble(g_symbol, SYMBOL_BID); }
    else { req.type = ORDER_TYPE_BUY; req.price = SymbolInfoDouble(g_symbol, SYMBOL_ASK); }
    if(!OrderSend(req, res)) ok = false;
  }
  return ok;
}

bool CloseSelfByPairId(const string pair_id)
{
  // 1) Try in-memory cache first
  int cidx = CacheFindIndexByPairId(pair_id);
  if(cidx>=0)
  {
    ulong ticket = g_cache_tickets[cidx];
    if(PositionSelectByTicket(ticket))
    {
      if((string)PositionGetString(POSITION_SYMBOL)==g_symbol && (long)PositionGetInteger(POSITION_MAGIC)==g_magic)
      {
        long type = PositionGetInteger(POSITION_TYPE);
        double volume = PositionGetDouble(POSITION_VOLUME);
        MqlTradeRequest req; MqlTradeResult res; ZeroMemory(req); ZeroMemory(res);
        req.action = TRADE_ACTION_DEAL; req.symbol=g_symbol; req.volume=volume; req.magic=g_magic; req.deviation=input_slippage_points; req.position=ticket;
        int fillingFlags2 = (int)SymbolInfoInteger(g_symbol, SYMBOL_FILLING_MODE);
        if((fillingFlags2 & SYMBOL_FILLING_FOK) != 0) req.type_filling = ORDER_FILLING_FOK; else if((fillingFlags2 & SYMBOL_FILLING_IOC) != 0) req.type_filling = ORDER_FILLING_IOC; else req.type_filling = ORDER_FILLING_RETURN;
        req.type_time = ORDER_TIME_GTC;
        if(type==POSITION_TYPE_BUY){ req.type=ORDER_TYPE_SELL; req.price=SymbolInfoDouble(g_symbol, SYMBOL_BID);} else { req.type=ORDER_TYPE_BUY; req.price=SymbolInfoDouble(g_symbol, SYMBOL_ASK);} 
        return OrderSend(req, res);
      }
    }
  }
  // 2) Try map file pair_id -> ticket
  string mapContent; if(FileReadAll(PathPairMapSelf(), mapContent))
  {
    string lines[]; int ln = StringSplit(TrimAll(mapContent), '\n', lines);
    for(int k=0;k<ln;k++)
    {
      string cols[]; int cn=StringSplit(TrimAll(lines[k]), ',', cols); if(cn<2) continue;
      if(cols[0]!=pair_id) continue;
      ulong ticket = (ulong)StringToInteger(cols[1]);
      if(PositionSelectByTicket(ticket))
      {
        if((string)PositionGetString(POSITION_SYMBOL)==g_symbol && (long)PositionGetInteger(POSITION_MAGIC)==g_magic)
        {
          long type = PositionGetInteger(POSITION_TYPE);
          double volume = PositionGetDouble(POSITION_VOLUME);
          MqlTradeRequest req; MqlTradeResult res; ZeroMemory(req); ZeroMemory(res);
          req.action = TRADE_ACTION_DEAL; req.symbol=g_symbol; req.volume=volume; req.magic=g_magic; req.deviation=input_slippage_points; req.position=ticket;
          int fillingFlags2 = (int)SymbolInfoInteger(g_symbol, SYMBOL_FILLING_MODE);
          if((fillingFlags2 & SYMBOL_FILLING_FOK) != 0) req.type_filling = ORDER_FILLING_FOK; else if((fillingFlags2 & SYMBOL_FILLING_IOC) != 0) req.type_filling = ORDER_FILLING_IOC; else req.type_filling = ORDER_FILLING_RETURN;
          req.type_time = ORDER_TIME_GTC;
          if(type==POSITION_TYPE_BUY){ req.type=ORDER_TYPE_SELL; req.price=SymbolInfoDouble(g_symbol, SYMBOL_BID);} else { req.type=ORDER_TYPE_BUY; req.price=SymbolInfoDouble(g_symbol, SYMBOL_ASK);} 
          return OrderSend(req, res);
        }
      }
    }
  }
  // 3) Fallback: scan positions_self.csv for ticket with this pair_id
  string posC; if(FileReadAll(PathPositionsSelf(), posC))
  {
    string rows[]; int rn = StringSplit(TrimAll(posC), '\n', rows);
    for(int i=0;i<rn;i++)
    {
      string cols[]; int cn = StringSplit(TrimAll(rows[i]), ',', cols); if(cn<2) continue;
      if(cols[0]!=pair_id) continue;
      ulong ticket = (ulong)StringToInteger(cols[1]);
      if(PositionSelectByTicket(ticket))
      {
        if((string)PositionGetString(POSITION_SYMBOL)==g_symbol && (long)PositionGetInteger(POSITION_MAGIC)==g_magic)
        {
          long type = PositionGetInteger(POSITION_TYPE);
          double volume = PositionGetDouble(POSITION_VOLUME);
          MqlTradeRequest req; MqlTradeResult res; ZeroMemory(req); ZeroMemory(res);
          req.action = TRADE_ACTION_DEAL; req.symbol=g_symbol; req.volume=volume; req.magic=g_magic; req.deviation=input_slippage_points; req.position=ticket;
          int fillingFlags2 = (int)SymbolInfoInteger(g_symbol, SYMBOL_FILLING_MODE);
          if((fillingFlags2 & SYMBOL_FILLING_FOK) != 0) req.type_filling = ORDER_FILLING_FOK; else if((fillingFlags2 & SYMBOL_FILLING_IOC) != 0) req.type_filling = ORDER_FILLING_IOC; else req.type_filling = ORDER_FILLING_RETURN;
          req.type_time = ORDER_TIME_GTC;
          if(type==POSITION_TYPE_BUY){ req.type=ORDER_TYPE_SELL; req.price=SymbolInfoDouble(g_symbol, SYMBOL_BID);} else { req.type=ORDER_TYPE_BUY; req.price=SymbolInfoDouble(g_symbol, SYMBOL_ASK);} 
          return OrderSend(req, res);
        }
      }
    }
  }
  return false;
}

// Find the newest position ticket for current symbol/magic (hedge accounts)
ulong GetNewestPositionTicket()
{
  ulong bestTicket = 0; long bestTime = 0;
  for(int i=PositionsTotal()-1; i>=0; --i)
  {
    ulong ticket = PositionGetTicket(i);
    if(!PositionSelectByTicket(ticket)) continue;
    if((string)PositionGetString(POSITION_SYMBOL) != g_symbol) continue;
    if((long)PositionGetInteger(POSITION_MAGIC) != g_magic) continue;
    long t = (long)PositionGetInteger(POSITION_TIME);
    if(t >= bestTime){ bestTime = t; bestTicket = ticket; }
  }
  return bestTicket;
}

int PeerOpenCount()
{
   static int g_last_valid_peer_count = 0;
   static ulong g_last_valid_read_ms = 0;
   
   string s; 
   if(!FileReadAll(PathPositionsPeer(), s)) 
   {
      // File read failed - use last known value if recent (within 5 seconds)
      if((NowMs() - g_last_valid_read_ms) < 5000) return g_last_valid_peer_count;
      return -1;
   }
   
   string rows[]; int n = StringSplit(TrimAll(s), '\n', rows);
   int count=0;
   for(int i=0;i<n;i++)
   {
      string line = TrimAll(rows[i]); if(StringLen(line)==0) continue;
      string c[]; int cn = StringSplit(line, ',', c);
      if(cn>=2 && c[0]!="" && c[0]!="N/A") count++;
   }
   
   // Cache valid result to prevent false negatives
   g_last_valid_peer_count = count;
   g_last_valid_read_ms = NowMs();
   return count;
}

void MasterReconcilePositions()
{
  if(!(input_role==ROLE_MASTER)) return;
  if(IsInSaturdayQuietWindow()) return; // Saturday quiet window: skip reconcile
  
  // แทนที่การ return เมื่อ !g_peer_alive ด้วย conditional logic
  bool safe_to_reconcile = g_peer_alive;
  
  // ยอมให้ reconcile ในกรณีฉุกเฉิน แม้ peer ไม่ alive
  if(!g_stable_peer_alive)
  {
     // เช็คว่ามี position file ที่อ่านได้หรือไม่
     string peerContent;
     bool can_read_peer = FileReadAll(PathPositionsPeer(), peerContent);
     
      // หาก peer file อ่านได้และมี content ให้ทำ reconcile แบบระมัดระวัง
      if(can_read_peer && StringLen(TrimAll(peerContent)) > 0)
      {
         // เช็คว่า peer heartbeat ไม่เก่าเกิน 30 วินาที (ใช้ heartbeat แทน position file)
         ulong peer_hb_age = GetFileAgeFromContent(PathHeartbeatPeer());
         if(peer_hb_age <= 30000) // 30 วินาที
         {
            safe_to_reconcile = true;
            g_reconcile_emergency_count++;
            
            // Throttle log: first occurrence + every 60 seconds
            ulong now_log = NowMs();
            if(g_last_reconcile_emergency_log_ms == 0 || 
               (now_log - g_last_reconcile_emergency_log_ms) >= 60000)
            {
               LogEvent("RECONCILE_EMERGENCY", 
                        StringFormat("peer_not_alive_but_heartbeat_fresh;hb_age_ms=%I64u;occurrences=%d;interval_ms=%I64u", 
                        peer_hb_age, g_reconcile_emergency_count, 
                        (now_log - g_last_reconcile_emergency_log_ms)));
               g_last_reconcile_emergency_log_ms = now_log;
               g_reconcile_emergency_count = 0;
            }
         }
      }
  }
  
  if(!safe_to_reconcile) return;
  
  // CRITICAL: Skip reconcile during grace period to prevent immediate close after open
  if(NowMs() < g_open_grace_until_ms) {
     int selfNowTmp = CountOpenPairs();
     int peerNowTmp = PeerOpenCount();
     if(peerNowTmp<0) return;
    bool peerDropTmp = (peerNowTmp < g_prev_peer_pairs) && (selfNowTmp > 0);
    bool selfDropTmp = (selfNowTmp < g_prev_self_pairs) && (peerNowTmp > 0);
    if(peerDropTmp)
     {
        LogEvent("RECONCILE_PEER_MANUAL_CLOSE", StringFormat("peer_closed_manually;self=%d;peer=%d", selfNowTmp, peerNowTmp));
        LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_PEER_MANUAL;self=%d;peer=%d", selfNowTmp, peerNowTmp));
        string cmd_id0 = NewCmdId(); ulong created_ms0 = NowMs(); int expire_ms0 = input_cmd_expire_ms;
        string line0 = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id0, (long)g_seq, "N/A", "CLOSE", created_ms0, expire_ms0);
        FileWriteAllAtomic(PathCloseCmd(), line0);
        LogEvent("RECONCILE_MASTER_FOLLOW_CLOSE", StringFormat("cmd_id=%s;reason=PEER_MANUAL_CLOSE", cmd_id0));
        if(DryEnabled()){
           if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){ string line0 = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id0, (long)g_seq, "N/A", "CLOSE", created_ms0, expire_ms0); FileWriteAllAtomic(PathCloseCmd(), line0); string ackSelf0=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id0, (long)g_seq, "N/A", 1, 0); FileWriteAll(PathCloseAckSelf(), ackSelf0);} 
            g_prev_self_pairs=selfNowTmp; g_prev_peer_pairs=peerNowTmp; 
            return; 
        }
        bool ok0 = CloseAllByMagic(); CompactPairMapSelf(); WritePositions(); 
        string ack20 = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id0, (long)g_seq, "N/A", ok0?1:0, ok0?0:(int)GetLastError()); 
        FileWriteAll(PathCloseAckSelf(), ack20);
        if(ok0){ string line0 = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id0, (long)g_seq, "N/A", "CLOSE", created_ms0, expire_ms0); FileWriteAllAtomic(PathCloseCmd(), line0); }
        else {LogEvent("CLOSE_LOCAL_FAIL", StringFormat("reason=RECONCILE;err=%d", GetLastError()));}
        g_prev_self_pairs=selfNowTmp; g_prev_peer_pairs=peerNowTmp; 
        return;
     }
    if(selfDropTmp)
    {
       // Master manual close detected during grace: broadcast CLOSE to slave
       LogEvent("RECONCILE_SELF_MANUAL_CLOSE", StringFormat("self_closed_manually;self=%d;peer=%d", selfNowTmp, peerNowTmp));
       LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_SELF_MANUAL;self=%d;peer=%d", selfNowTmp, peerNowTmp));
       string cmd_idS = NewCmdId(); ulong created_msS = NowMs(); int expire_msS = input_cmd_expire_ms;
       string lineS = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_idS, (long)g_seq, "N/A", "CLOSE", created_msS, expire_msS);
       FileWriteAllAtomic(PathCloseCmd(), lineS);
       LogEvent("RECONCILE_MASTER_BROADCAST_CLOSE", StringFormat("cmd_id=%s;reason=SELF_MANUAL_CLOSE", cmd_idS));
       if(DryEnabled() && DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
       {
          string ackSelfS = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_idS, (long)g_seq, "N/A", 1, 0);
          FileWriteAll(PathCloseAckSelf(), ackSelfS);
       }
       g_prev_self_pairs=selfNowTmp; g_prev_peer_pairs=peerNowTmp; 
       return; 
    }
    g_prev_self_pairs = selfNowTmp; 
    g_prev_peer_pairs = peerNowTmp; 
    return; 
  }
  
  // ENHANCED: Add grace period after master opens order to prevent immediate reconcile
  if(g_last_cmd_id != g_master_last_cmd && g_last_cmd_id != "")
  {
     g_master_last_open_ms = NowMs();
     g_master_last_cmd = g_last_cmd_id;
     LogEvent("RECONCILE_GRACE_START", StringFormat("cmd_id=%s;freeze_seconds=%d", g_last_cmd_id, input_reconcile_freeze_seconds));
  }
  // Skip reconcile after master sends open command
  ulong grace_elapsed = (g_master_last_open_ms > 0) ? (NowMs() - g_master_last_open_ms) : 999999;
  ulong grace_limit = (ulong)(input_reconcile_freeze_seconds * 1000);
  if(g_master_last_open_ms > 0 && grace_elapsed < grace_limit) 
  {
     int selfNowTmp2 = CountOpenPairs();
     int peerNowTmp2 = PeerOpenCount();
     if(peerNowTmp2<0) return;
     bool peerDropTmp2 = (peerNowTmp2 < g_prev_peer_pairs) && (selfNowTmp2 > 0);
     bool selfDropTmp2 = (selfNowTmp2 < g_prev_self_pairs) && (peerNowTmp2 > 0);
     if(peerDropTmp2)
     {
        LogEvent("RECONCILE_PEER_MANUAL_CLOSE", StringFormat("peer_closed_manually;self=%d;peer=%d", selfNowTmp2, peerNowTmp2));
        LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_PEER_MANUAL;self=%d;peer=%d", selfNowTmp2, peerNowTmp2));
        string cmd_id1 = NewCmdId(); ulong created_ms1 = NowMs(); int expire_ms1 = input_cmd_expire_ms;
        string line1 = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id1, (long)g_seq, "N/A", "CLOSE", created_ms1, expire_ms1);
        FileWriteAllAtomic(PathCloseCmd(), line1);
        LogEvent("RECONCILE_MASTER_FOLLOW_CLOSE", StringFormat("cmd_id=%s;reason=PEER_MANUAL_CLOSE", cmd_id1));
        if(DryEnabled()){
           if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){ string line1 = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id1, (long)g_seq, "N/A", "CLOSE", created_ms1, expire_ms1); FileWriteAllAtomic(PathCloseCmd(), line1); string ackSelf1=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id1, (long)g_seq, "N/A", 1, 0); FileWriteAll(PathCloseAckSelf(), ackSelf1);} 
            g_prev_self_pairs=selfNowTmp2; g_prev_peer_pairs=peerNowTmp2; 
            return; 
        }
        bool ok1 = CloseAllByMagic(); CompactPairMapSelf(); WritePositions(); 
        string ack21 = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id1, (long)g_seq, "N/A", ok1?1:0, ok1?0:(int)GetLastError()); 
        FileWriteAll(PathCloseAckSelf(), ack21);
        if(ok1){ string line1 = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id1, (long)g_seq, "N/A", "CLOSE", created_ms1, expire_ms1); FileWriteAllAtomic(PathCloseCmd(), line1); }
        else{LogEvent("CLOSE_LOCAL_FAIL", StringFormat("reason=RECONCILE;err=%d", (int)GetLastError()));}
        g_prev_self_pairs=selfNowTmp2; g_prev_peer_pairs=peerNowTmp2; 
        return;
     }
     if(selfDropTmp2)
     {
        LogEvent("RECONCILE_SELF_MANUAL_CLOSE", StringFormat("self_closed_manually;self=%d;peer=%d", selfNowTmp2, peerNowTmp2));
        LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_SELF_MANUAL;self=%d;peer=%d", selfNowTmp2, peerNowTmp2));
        string cmd_id1s = NewCmdId(); ulong created_ms1s = NowMs(); int expire_ms1s = input_cmd_expire_ms;
        string line1s = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id1s, (long)g_seq, "N/A", "CLOSE", created_ms1s, expire_ms1s);
        FileWriteAllAtomic(PathCloseCmd(), line1s);
        LogEvent("RECONCILE_MASTER_BROADCAST_CLOSE", StringFormat("cmd_id=%s;reason=SELF_MANUAL_CLOSE", cmd_id1s));
        if(DryEnabled() && DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
        {
           string ackSelf1s = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id1s, (long)g_seq, "N/A", 1, 0);
           FileWriteAll(PathCloseAckSelf(), ackSelf1s);
        }
        g_prev_self_pairs=selfNowTmp2; g_prev_peer_pairs=peerNowTmp2; 
        return;
     }
     g_prev_self_pairs = selfNowTmp2; 
     g_prev_peer_pairs = peerNowTmp2; 
     return;
  }
  
  // Keep mapping/positions fresh before diffing
  RebuildPairMapSelfFromCache();
  WritePositions();
  // Compute counts early to detect manual drop
  int selfNow = CountOpenPairs(); int peerNow = PeerOpenCount(); if(peerNow<0) return;
  // Freeze reconcile briefly after both sides opened to avoid post-open thrash
  if(g_last_pair_both_open_time>0)
  {
    int el = (int)(TimeCurrent() - g_last_pair_both_open_time);
    if(el < input_reconcile_freeze_seconds) {
      // During freeze, still honor manual drops immediately
      if(selfNow < g_prev_self_pairs && peerNow > 0)
      {
        LogEvent("RECONCILE_SELF_MANUAL_CLOSE", StringFormat("self_closed_manually;self=%d;peer=%d", selfNow, peerNow));
        LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_SELF_MANUAL;self=%d;peer=%d", selfNow, peerNow));
        string cmd_idF = NewCmdId(); ulong created_msF = NowMs(); int expire_msF = input_cmd_expire_ms;
        string lineF = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_idF, (long)g_seq, "N/A", "CLOSE", created_msF, expire_msF);
        FileWriteAllAtomic(PathCloseCmd(), lineF);
        LogEvent("RECONCILE_MASTER_BROADCAST_CLOSE", StringFormat("cmd_id=%s;reason=SELF_MANUAL_CLOSE", cmd_idF));
        if(DryEnabled() && DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
        {
          string ackSelfF = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_idF, (long)g_seq, "N/A", 1, 0);
          FileWriteAll(PathCloseAckSelf(), ackSelfF);
        }
        g_prev_self_pairs=selfNow; g_prev_peer_pairs=peerNow; 
        return;
      }
      if(peerNow < g_prev_peer_pairs && selfNow > 0)
      {
        LogEvent("RECONCILE_PEER_MANUAL_CLOSE", StringFormat("peer_closed_manually;self=%d;peer=%d", selfNow, peerNow));
        LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_PEER_MANUAL;self=%d;peer=%d", selfNow, peerNow));
        string cmd_idF2 = NewCmdId(); ulong created_msF2 = NowMs(); int expire_msF2 = input_cmd_expire_ms;
        string lineF2 = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_idF2, (long)g_seq, "N/A", "CLOSE", created_msF2, expire_msF2);
        FileWriteAllAtomic(PathCloseCmd(), lineF2);
        LogEvent("RECONCILE_MASTER_FOLLOW_CLOSE", StringFormat("cmd_id=%s;reason=PEER_MANUAL_CLOSE", cmd_idF2));
        if(DryEnabled() && DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
        {
          string ackSelfF2 = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_idF2, (long)g_seq, "N/A", 1, 0);
          FileWriteAll(PathCloseAckSelf(), ackSelfF2);
        }
        g_prev_self_pairs=selfNow; g_prev_peer_pairs=peerNow; 
        return;
      }
      g_prev_self_pairs=selfNow; g_prev_peer_pairs=peerNow; return;
    }
  }
  bool manualDrop = (selfNow < g_prev_self_pairs) || (peerNow < g_prev_peer_pairs);
  if(manualDrop) 
  {
     LogEvent("RECONCILE_MANUAL_DROP", StringFormat("selfNow=%d;peerNow=%d;prevSelf=%d;prevPeer=%d", selfNow, peerNow, g_prev_self_pairs, g_prev_peer_pairs));
     // ENHANCED: Add detailed debugging for false positives
     string peerContent; bool peerReadOk = FileReadAll(PathPositionsPeer(), peerContent);
     LogEvent("RECONCILE_DEBUG", StringFormat("PositionsTotal=%d;peer_file_ok=%s;peer_content_len=%d;peer_alive=%s", 
              PositionsTotal(), peerReadOk?"true":"false", StringLen(TrimAll(peerContent)), g_peer_alive?"true":"false"));
  }
  
  // Handle manual drops immediately - if peer closed manually, master should close too
  if(manualDrop && peerNow < g_prev_peer_pairs && selfNow > 0)
  {
     LogEvent("RECONCILE_PEER_MANUAL_CLOSE", StringFormat("peer_closed_manually;self=%d;peer=%d", selfNow, peerNow));
     LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_PEER_MANUAL;self=%d;peer=%d", selfNow, peerNow));
     string cmd_id = NewCmdId(); ulong created_ms = NowMs(); int expire_ms = input_cmd_expire_ms;
     string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
     FileWriteAllAtomic(PathCloseCmd(), line);
     LogEvent("RECONCILE_MASTER_FOLLOW_CLOSE", StringFormat("cmd_id=%s;reason=PEER_MANUAL_CLOSE", cmd_id));
     if(DryEnabled()){ if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){ string ackSelf=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0); FileWriteAll(PathCloseAckSelf(), ackSelf);} g_prev_self_pairs=selfNow; g_prev_peer_pairs=peerNow; return; }
     bool ok = CloseAllByMagic(); CompactPairMapSelf(); WritePositions(); 
     string ack2 = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError()); 
     FileWriteAll(PathCloseAckSelf(), ack2);
     g_prev_self_pairs=selfNow; g_prev_peer_pairs=peerNow; 
     return;
  }
  
  // Skip only if not a manual drop
  if(!manualDrop && g_waiting_slave_open_ack && (NowMs()-g_pending_open_created_ms) <= (ulong)input_ack_timeout_ms) return;
  if(!manualDrop && g_last_peer_open_ack_ms>0 && (NowMs()-g_last_peer_open_ack_ms) < (ulong)input_ack_timeout_ms) return;
  // In debug hold, reconcile only when manual close detected (pair count drop)
  if(input_debug_buttons_enabled && g_debug_hold_open)
  {
    if(!manualDrop) return;
  }
  // Enhanced throttling: reduce minimum interval for faster manual close detection
  ulong min_reconcile_interval = MathMax((ulong)input_reconcile_interval_ms, 1000);
  if((NowMs()-g_last_reconcile_ms) < min_reconcile_interval) return;
  g_last_reconcile_ms = NowMs();
  // Deterministic pair-wise diff first: act on any specific missing/excess pair id (one per cycle)
  {
    // ENHANCED: Add aggressive throttling to prevent reconcile loop - but don't update prev_pairs during throttle
    static ulong last_reconcile_action_ms = 0;
    if((NowMs() - last_reconcile_action_ms) < 2000) { // Reduced to 2 seconds for faster manual close detection
       return; // Don't update prev_pairs during throttle
    }
    
    // CRITICAL: Skip pair-wise reconcile during grace period after master opens
    ulong grace_elapsed_pair = (g_master_last_open_ms > 0) ? (NowMs() - g_master_last_open_ms) : 999999;
    ulong grace_limit_pair = (ulong)(input_reconcile_freeze_seconds * 1000);
    if(g_master_last_open_ms > 0 && grace_elapsed_pair < grace_limit_pair) 
    {
       LogEvent("RECONCILE_PAIRWISE_GRACE_SKIP", StringFormat("elapsed_ms=%I64u;limit_ms=%I64u", grace_elapsed_pair, grace_limit_pair));
       return; // Don't update prev_pairs during grace period
    }
    
    string peerPos, selfPos; string pRows[]; string sRows[]; int pn=0, sn=0;
    if(FileReadAll(PathPositionsPeer(), peerPos)) pn = StringSplit(TrimAll(peerPos), '\n', pRows);
    if(FileReadAll(PathPositionsSelf(), selfPos)) sn = StringSplit(TrimAll(selfPos), '\n', sRows);
    
    // DEBUG: Log positions file contents only when there's N/A or mismatch
    bool has_na_self = (StringFind(selfPos, "N/A") >= 0);
    bool has_na_peer = (StringFind(peerPos, "N/A") >= 0);
    bool has_mismatch = (sn != pn);
    if(has_na_self || has_na_peer || has_mismatch)
    {
       LogEvent("RECONCILE_POSITIONS_DEBUG", StringFormat("self_lines=%d;peer_lines=%d;has_na_self=%s;has_na_peer=%s;self_content=%s;peer_content=%s", 
                 sn, pn, has_na_self?"true":"false", has_na_peer?"true":"false", 
                 StringSubstr(selfPos, 0, MathMin(200, StringLen(selfPos))), StringSubstr(peerPos, 0, MathMin(200, StringLen(peerPos)))));
    }
    
    // extra on peer -> ask peer to close
    string pidExtraPeer="";
    ulong ticketExtraPeer=0;
    for(int i=0;i<pn && pidExtraPeer==""; ++i)
    { 
      string c[]; int cn=StringSplit(TrimAll(pRows[i]), ',', c); 
      if(cn>=2)
      { 
        string pid=c[0]; 
        ulong tkt=(ulong)StringToInteger(c[1]);
        
        // Match by pair_id first (if valid)
        if(pid!="" && pid!="N/A")
        {
          bool found=false; 
          for(int j=0;j<sn; ++j)
          { 
            string c2[]; int c2n=StringSplit(TrimAll(sRows[j]), ',', c2); 
            if(c2n>=1 && c2[0]==pid){ found=true; break; } 
          } 
          if(!found) pidExtraPeer=pid;
        }
        // Fallback: if pair_id is N/A, match by ticket to avoid false positive
        else if(pid=="N/A" && tkt>0)
        {
          bool foundByTicket=false;
          for(int j=0;j<sn; ++j)
          { 
            string c2[]; int c2n=StringSplit(TrimAll(sRows[j]), ',', c2); 
            if(c2n>=2)
            {
              ulong selfTkt=(ulong)StringToInteger(c2[1]);
              if(selfTkt==tkt){ foundByTicket=true; break; }
            }
          }
          if(!foundByTicket){ pidExtraPeer=pid; ticketExtraPeer=tkt; }
        }
      } 
    }
    if(pidExtraPeer!="")
    {
      last_reconcile_action_ms = NowMs(); // Update throttle timestamp
      LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_PEER_EXTRA;pair_id=%s", pidExtraPeer));
      string cmd_id = NewCmdId(); ulong created_ms = NowMs(); int expire_ms = input_cmd_expire_ms;
      LogEvent("RECONCILE_PAIRWISE_TO_CLOSE_ALL", StringFormat("peer_extra_pair=%s", pidExtraPeer));
      string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
      FileWriteAllAtomic(PathCloseCmd(), line);
      if(DryEnabled() && DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){ string ackSelf=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0); FileWriteAll(PathCloseAckSelf(), ackSelf);} 
      g_prev_self_pairs=selfNow; g_prev_peer_pairs=peerNow; return;
    }
    // extra on self -> close self
    string pidExtraSelf="";
    ulong ticketExtraSelf=0;
    for(int i=0;i<sn && pidExtraSelf==""; ++i)
    { 
      string c[]; int cn=StringSplit(TrimAll(sRows[i]), ',', c); 
      if(cn>=2)
      { 
        string pid=c[0]; 
        ulong tkt=(ulong)StringToInteger(c[1]);
        
        // Match by pair_id first (if valid)
        if(pid!="" && pid!="N/A")
        {
          bool found=false; 
          for(int j=0;j<pn; ++j)
          { 
            string c2[]; int c2n=StringSplit(TrimAll(pRows[j]), ',', c2); 
            if(c2n>=1 && c2[0]==pid){ found=true; break; } 
          } 
          if(!found) pidExtraSelf=pid;
        }
        // Fallback: if pair_id is N/A, match by ticket to avoid false positive
        else if(pid=="N/A" && tkt>0)
        {
          bool foundByTicket=false;
          for(int j=0;j<pn; ++j)
          { 
            string c2[]; int c2n=StringSplit(TrimAll(pRows[j]), ',', c2); 
            if(c2n>=2)
            {
              ulong peerTkt=(ulong)StringToInteger(c2[1]);
              if(peerTkt==tkt){ foundByTicket=true; break; }
            }
          }
          if(!foundByTicket){ pidExtraSelf=pid; ticketExtraSelf=tkt; }
        }
      } 
    }
    if(pidExtraSelf!="")
    {
      bool ok1 = CloseSelfByPairId(pidExtraSelf);
      if(ok1){ PairMapSelfDeleteByPairId(pidExtraSelf); WritePositions(); CompactPairMapSelf(); }
      string cmd_id = NewCmdId(); string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok1?1:0, ok1?0:(int)GetLastError()); FileWriteAll(PathCloseAckSelf(), ack);
      LogEvent("RECONCILE_CLOSE_SELF_EXTRA", StringFormat("pair_id=%s;ok=%d;err=%d", pidExtraSelf, ok1?1:0, ok1?0:(int)GetLastError()));
      g_prev_self_pairs=selfNow; g_prev_peer_pairs=peerNow; return;
    }
  }
  int self = selfNow; int peer = peerNow;
  int diff = (self>peer)? (self-peer) : (peer-self);
  if(!manualDrop && diff<=1 && (NowMs()-g_pending_open_created_ms) <= (ulong)input_ack_timeout_ms) { g_prev_self_pairs=self; g_prev_peer_pairs=peer; return; }
  if(self==peer) { g_reconcile_mismatch_streak = 0; g_prev_self_pairs=self; g_prev_peer_pairs=peer; return; }
  // If exactly one mismatch, fix the specific side only (pair-wise reconcile)
  if(diff==1)
  {
    if(self < peer)
    {
      // Master has fewer -> instruct peer to close the extra pair using positions diff
      string peerPos, selfPos; string pRows[]; string sRows[]; int pn=0, sn=0;
      if(FileReadAll(PathPositionsPeer(), peerPos)) pn = StringSplit(TrimAll(peerPos), '\n', pRows);
      if(FileReadAll(PathPositionsSelf(), selfPos)) sn = StringSplit(TrimAll(selfPos), '\n', sRows);
      string pickPair="";
      for(int i=0;i<pn && pickPair=="";++i){ string cols[]; int cn=StringSplit(TrimAll(pRows[i]), ',', cols); if(cn>=1){ string pid=cols[0]; bool found=false; for(int j=0;j<sn;++j){ string c2[]; int c2n=StringSplit(TrimAll(sRows[j]), ',', c2); if(c2n>=1 && c2[0]==pid){ found=true; break; } } if(!found && pid!="N/A" && pid!="") pickPair=pid; } }
      // Fallback: resolve pair_id via ticket from peer positions and peer map
      if(pickPair=="")
      {
        for(int i=0;i<pn && pickPair=="";++i)
        {
          string cols[]; int cn=StringSplit(TrimAll(pRows[i]), ',', cols); if(cn>=2)
          {
            string tStr = cols[1]; string mapContent; if(FileReadAll(PathPairMapPeer(), mapContent))
            {
              string ml[]; int mn=StringSplit(TrimAll(mapContent), '\n', ml);
              for(int m=0;m<mn && pickPair=="";++m){ string mc[]; int mcn=StringSplit(TrimAll(ml[m]), ',', mc); if(mcn>=2){ if(mc[1]==tStr && mc[0]!="" && mc[0]!="N/A") pickPair=mc[0]; } }
            }
          }
        }
      }
      if(pickPair=="") { g_prev_self_pairs=self; g_prev_peer_pairs=peer; return; }
      string cmd_id = NewCmdId(); ulong created_ms = NowMs(); int expire_ms = input_cmd_expire_ms;
      string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
      FileWriteAllAtomic(PathCloseCmd(), line);
      LogEvent("RECONCILE_SELF_EXTRA_TO_CLOSE_ALL", StringFormat("pair_id=%s;cmd_id=%s", pickPair, cmd_id));
      if(DryEnabled()) { if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){ string ackSelf=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0); FileWriteAll(PathCloseAckSelf(), ackSelf);} g_prev_self_pairs=self; g_prev_peer_pairs=peer; return; }
      g_prev_self_pairs=self; g_prev_peer_pairs=peer; return;
    }
    else
    {
      // Master has more -> close self pair that is absent on peer
      string peerPos, selfPos; string pRows[]; string sRows[]; int pn=0, sn=0;
      if(FileReadAll(PathPositionsPeer(), peerPos)) pn = StringSplit(TrimAll(peerPos), '\n', pRows);
      if(FileReadAll(PathPositionsSelf(), selfPos)) sn = StringSplit(TrimAll(selfPos), '\n', sRows);
      string pickPair="";
      for(int i=0;i<sn && pickPair=="";++i){ string cols[]; int cn=StringSplit(TrimAll(sRows[i]), ',', cols); if(cn>=1){ string pid=cols[0]; bool found=false; for(int j=0;j<pn;++j){ string c2[]; int c2n=StringSplit(TrimAll(pRows[j]), ',', c2); if(c2n>=1 && c2[0]==pid){ found=true; break; } } if(!found && pid!="N/A" && pid!="") pickPair=pid; } }
      // Fallback: resolve self pair_id via ticket from self positions and self map
      if(pickPair=="")
      {
        for(int i=0;i<sn && pickPair=="";++i)
        {
          string cols[]; int cn=StringSplit(TrimAll(sRows[i]), ',', cols); if(cn>=2)
          {
            string tStr = cols[1]; string mapContent; if(FileReadAll(PathPairMapSelf(), mapContent))
            {
              string ml[]; int mn=StringSplit(TrimAll(mapContent), '\n', ml);
              for(int m=0;m<mn && pickPair=="";++m){ string mc[]; int mcn=StringSplit(TrimAll(ml[m]), ',', mc); if(mcn>=2){ if(mc[1]==tStr && mc[0]!="" && mc[0]!="N/A") pickPair=mc[0]; } }
            }
          }
        }
      }
      // Additional fallback: compare pair_map_self vs pair_map_peer to find pair_id missing on peer
      if(pickPair=="")
      {
        string selfMap, peerMap; if(FileReadAll(PathPairMapSelf(), selfMap) && FileReadAll(PathPairMapPeer(), peerMap))
        {
          string sLines[], pLines[]; int sn2=StringSplit(TrimAll(selfMap), '\n', sLines); int pn2=StringSplit(TrimAll(peerMap), '\n', pLines);
          for(int si=0; si<sn2 && pickPair==""; ++si)
          {
            string sc[]; int scn=StringSplit(TrimAll(sLines[si]), ',', sc); if(scn<1) continue; string pid=sc[0]; if(pid==""||pid=="N/A") continue;
            bool onPeer=false; for(int pj=0; pj<pn2; ++pj){ string pc[]; int pcn=StringSplit(TrimAll(pLines[pj]), ',', pc); if(pcn>=1 && pc[0]==pid){ onPeer=true; break; } }
            if(!onPeer) pickPair=pid;
          }
        }
      }
      if(pickPair=="") { g_prev_self_pairs=self; g_prev_peer_pairs=peer; return; }
      bool ok1 = CloseSelfByPairId(pickPair);
      if(ok1){ PairMapSelfDeleteByPairId(pickPair); WritePositions(); CompactPairMapSelf(); }
      string cmd_id = NewCmdId(); string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok1?1:0, ok1?0:(int)GetLastError()); FileWriteAll(PathCloseAckSelf(), ack);
      LogEvent("RECONCILE_CLOSE_SELF_EXTRA", StringFormat("pair_id=%s;ok=%d;err=%d", pickPair, ok1?1:0, ok1?0:(int)GetLastError()));
      g_prev_self_pairs=self; g_prev_peer_pairs=peer; return;
    }
  }
  // Require mismatch to persist across multiple checks to avoid transient closes
  g_reconcile_mismatch_streak++;
  if(g_reconcile_mismatch_streak < 2) { g_prev_self_pairs=self; g_prev_peer_pairs=peer; return; }
  g_reconcile_mismatch_streak = 0;
  // Force both sides to close to maintain full hedge
  LogEvent("CLOSE_TRIGGER", StringFormat("source=RECONCILE_FORCE_BOTH;self=%d;peer=%d", self, peer));
  string cmd_id = NewCmdId(); ulong created_ms = NowMs(); int expire_ms = input_cmd_expire_ms;
  string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
  FileWriteAllAtomic(PathCloseCmd(), line);
  LogEvent("RECONCILE_FORCE_BOTH_CLOSE", StringFormat("cmd_id=%s;self=%d;peer=%d", cmd_id, self, peer));
  if(DryEnabled()){ if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){ string ackSelf=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0); FileWriteAll(PathCloseAckSelf(), ackSelf);} g_prev_self_pairs=self; g_prev_peer_pairs=peer; return; }
  bool ok = CloseAllByMagic(); CompactPairMapSelf(); WritePositions(); string ack2 = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError()); FileWriteAll(PathCloseAckSelf(), ack2);
  g_prev_self_pairs=self; g_prev_peer_pairs=peer;
}

// Slave-side self-heal: if self has more pairs than peer, close the extra pair(s) locally
void SlaveLocalReconcile()
{
  if(input_role==ROLE_MASTER) return;
  if(IsInSaturdayQuietWindow()) return; // Saturday quiet window: skip local reconcile
  
  // แทนที่การ return เมื่อ !g_peer_alive ด้วย conditional logic
  bool safe_to_reconcile = g_peer_alive;
  
  // ยอมให้ reconcile ในกรณีฉุกเฉิน แม้ peer ไม่ alive
  if(!g_stable_peer_alive)
  {
     // เช็คว่ามี position file ที่อ่านได้หรือไม่
     string peerContent;
     bool can_read_peer = FileReadAll(PathPositionsPeer(), peerContent);
     
      // หาก peer file อ่านได้และมี content ให้ทำ reconcile แบบระมัดระวัง
      if(can_read_peer && StringLen(TrimAll(peerContent)) > 0)
      {
         // เช็คว่า peer heartbeat ไม่เก่าเกิน 30 วินาที (ใช้ heartbeat แทน position file)
         ulong peer_hb_age = GetFileAgeFromContent(PathHeartbeatPeer());
         if(peer_hb_age <= 30000) // 30 วินาที
         {
            safe_to_reconcile = true;
            g_slave_reconcile_emergency_count++;
            
            // Throttle log: first occurrence + every 60 seconds
            ulong now_log = NowMs();
            if(g_last_slave_reconcile_emergency_log_ms == 0 || 
               (now_log - g_last_slave_reconcile_emergency_log_ms) >= 60000)
            {
               LogEvent("SLAVE_RECONCILE_EMERGENCY", 
                        StringFormat("peer_not_alive_but_heartbeat_fresh;hb_age_ms=%I64u;occurrences=%d;interval_ms=%I64u", 
                        peer_hb_age, g_slave_reconcile_emergency_count, 
                        (now_log - g_last_slave_reconcile_emergency_log_ms)));
               g_last_slave_reconcile_emergency_log_ms = now_log;
               g_slave_reconcile_emergency_count = 0;
            }
         }
      }
  }
  
  if(!safe_to_reconcile) return;
  
  // CRITICAL: Add grace period to prevent immediate close after slave opens order
  if(g_last_processed_open_cmd_id != g_slave_last_processed_cmd && g_last_processed_open_cmd_id != "")
  {
     g_slave_last_open_ms = NowMs();
     g_slave_last_processed_cmd = g_last_processed_open_cmd_id;
  }
  // Dynamic grace: compute guard but allow immediate reconcile when self>peer
  int guard_ack_ms = (g_master_ack_timeout_ms>0 ? g_master_ack_timeout_ms : input_ack_timeout_ms) + 2000;
  int guard_close_ms = (g_master_close_cooldown_seconds>0 ? g_master_close_cooldown_seconds*1000 : input_close_cooldown_seconds*1000);
  int guard_ms = (int)MathMax((double)guard_ack_ms, (double)MathMax(guard_close_ms, 15000));
  // Evaluate mismatch early to allow immediate reconcile when self>peer even during guard
  int selfGuard = CountOpenPairs(); int peerGuard = PeerOpenCount(); if(peerGuard<0) return; bool needImmediate = (selfGuard > peerGuard);
   if(g_slave_last_open_ms > 0)
   {
      ulong elapsed = NowMs() - g_slave_last_open_ms;
      // CRITICAL FIX: Force minimum 10 second grace period for file sync
      if(elapsed < 10000) {
         return;
      }
      if(elapsed < (ulong)guard_ms && !needImmediate)
      {
         return;
      }
   }

  if((NowMs()-g_last_reconcile_ms) < (ulong)EffectiveHeartbeatTimeoutMs()/2 && !needImmediate) return; // light throttle with override
  g_last_reconcile_ms = NowMs();
  int self = CountOpenPairs(); int peer = PeerOpenCount(); if(peer<0) return;
  if(self <= peer) return;
  string peerPos, selfPos; string pRows[]; string sRows[]; int pn=0, sn=0;
  if(FileReadAll(PathPositionsPeer(), peerPos)) pn = StringSplit(TrimAll(peerPos), '\n', pRows);
  if(FileReadAll(PathPositionsSelf(), selfPos)) sn = StringSplit(TrimAll(selfPos), '\n', sRows);
  string pickPair="";
  for(int i=0;i<sn && pickPair=="";++i)
  {
    string cols[]; int cn=StringSplit(TrimAll(sRows[i]), ',', cols); if(cn>=1)
    {
      string pid=cols[0]; bool found=false; for(int j=0;j<pn;++j){ string c2[]; int c2n=StringSplit(TrimAll(pRows[j]), ',', c2); if(c2n>=1 && c2[0]==pid){ found=true; break; } }
      if(!found && pid!="N/A" && pid!="") pickPair=pid;
    }
  }
  if(pickPair=="")
  {
    for(int i=0;i<sn && pickPair=="";++i)
    {
      string cols[]; int cn=StringSplit(TrimAll(sRows[i]), ',', cols); if(cn>=2)
      {
        string tStr=cols[1]; string mapContent; if(FileReadAll(PathPairMapSelf(), mapContent))
        { string ml[]; int mn=StringSplit(TrimAll(mapContent), '\n', ml);
          for(int m=0;m<mn && pickPair=="";++m){ string mc[]; int mcn=StringSplit(TrimAll(ml[m]), ',', mc); if(mcn>=2){ if(mc[1]==tStr && mc[0]!="" && mc[0]!="N/A") pickPair=mc[0]; } } }
      }
    }
  }
  if(pickPair=="") return;
  bool ok1 = CloseSelfByPairId(pickPair);
  if(ok1){ PairMapSelfDeleteByPairId(pickPair); WritePositions(); CompactPairMapSelf(); }
  // Try to close any other extras in the same cycle
  int self2 = CountOpenPairs(); int peer2 = PeerOpenCount(); if(peer2>=0 && self2>peer2)
  {
    string peerPos2, selfPos2; string pRows2[]; string sRows2[]; int pn2=0, sn2=0;
    if(FileReadAll(PathPositionsPeer(), peerPos2)) pn2 = StringSplit(TrimAll(peerPos2), '\n', pRows2);
    if(FileReadAll(PathPositionsSelf(), selfPos2)) sn2 = StringSplit(TrimAll(selfPos2), '\n', sRows2);
    for(int i=0;i<sn2; ++i)
    {
      string c[]; int cn=StringSplit(TrimAll(sRows2[i]), ',', c); if(cn<1) continue; string pid=c[0]; if(pid==""||pid=="N/A") continue;
      bool found=false; for(int j=0;j<pn2;++j){ string c2[]; int c2n=StringSplit(TrimAll(pRows2[j]), ',', c2); if(c2n>=1 && c2[0]==pid){ found=true; break; } }
      if(!found)
      {
        if(CloseSelfByPairId(pid)){ PairMapSelfDeleteByPairId(pid); WritePositions(); CompactPairMapSelf(); }
      }
    }
  }
}

// -----------------------------
// Protocol helpers
// -----------------------------
string NewCmdId() 
{ 
   g_seq++; 
   return StringFormat("%s_%I64d_%u", input_channel_id, (long)TimeLocal(), (uint)g_seq);
}

void WriteHeartbeat()
{
   if(DrySuppressHeartbeat()) return;
   
   ulong now = NowMs();
   
   // Retry หาก write ล้มเหลวครั้งก่อน (รอ 100ms ก่อน retry)
   if(g_heartbeat_write_fail_count > 0 && g_last_heartbeat_write_attempt > 0 && 
      (now - g_last_heartbeat_write_attempt) < 100)
   {
      return;
   }
   
   g_last_heartbeat_write_attempt = now;
   
   double bal = AccountInfoDouble(ACCOUNT_BALANCE); double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   // Append local digits/point for cross-broker normalization
   string line = StringFormat("%I64u,%d,%I64d,%I64d,%s,%.2f,%.2f,%d,%.10f\n", now, __MQL5BUILD__, (long)AccountInfoInteger(ACCOUNT_LOGIN), (long)g_magic, "1.0.0", bal, eq, g_digits, g_point);
   
   // พยายาม write 2 ครั้งหาก fail
   int result = FileWriteAllAtomic(PathHeartbeatSelf(), line);
   if(result != 0 && g_heartbeat_write_fail_count < 1)
   {
      Sleep(50); // รอสั้น ๆ
      result = FileWriteAllAtomic(PathHeartbeatSelf(), line);
   }
   
   if(result == 0)
   {
      g_heartbeat_write_fail_count = 0;
      // Switch buffer for next write (Double Buffering)
      g_heartbeat_buffer_index = 1 - g_heartbeat_buffer_index;
   }
   else
   {
      g_heartbeat_write_fail_count++;
      if(g_heartbeat_write_fail_count > 5) g_heartbeat_write_fail_count = 5; // cap ไว้
      if(input_verbose_journal_logs)
         LogEvent("HEARTBEAT_WRITE_FAIL", StringFormat("error=%d;fail_count=%d", result, g_heartbeat_write_fail_count));
   }
   
   string acc = StringFormat("1,%.2f,%.2f,%I64u\n", bal, eq, now);
   FileWriteAll(PathAccountStatusSelf(), acc);
}

bool ReadMasterConfigForSlave()
{
   if(input_role==ROLE_MASTER) return false;
   string s; if(!FileReadAll(PathConfigMaster(), s)) return false;
   string f[]; int n = StringSplit(TrimAll(s), ',', f);
   if(n < 10) return false;
   // f[0]=version, f[1]=symbol, f[2]=side, f[3]=lotM, f[4]=lotS, f[5]=open_th, f[6]=close_th, f[7]=cooldown, f[8]=max_pairs, f[9]=updated_ms
   g_have_master_cmd = true;
   g_last_cmd_side = f[2];
   g_last_cmd_lot_master = StringToDouble(f[3]);
   g_last_cmd_lot_slave  = StringToDouble(f[4]);
   g_have_master_th = true;
   g_last_cmd_open_th = (int)StringToInteger(f[5]);
   g_last_cmd_close_th = (int)StringToInteger(f[6]);
   g_last_cmd_seen_ms = NowMs();
   // Optional dry-run fields from master
   if(n >= 16)
   {
      g_master_dry_enabled = (StringToInteger(f[10])!=0);
      g_master_dry_mode = (int)StringToInteger(f[11]);
      g_master_dry_delay_ms = (int)StringToInteger(f[12]);
      g_master_dry_drop = (int)StringToInteger(f[13]);
      g_master_dry_override_expire_ms = (int)StringToInteger(f[14]);
      g_master_dry_suppress_heartbeat = (StringToInteger(f[15])!=0);
   }
   // Guards/Timeouts starting from index 16 if present
   if(n >= 30)
   {
      g_master_max_spread_self = (int)StringToInteger(f[16]);
      g_master_max_spread_peer = (int)StringToInteger(f[17]);
      g_master_quotes_fresh_ms = (int)StringToInteger(f[18]);
      g_master_file_poll_ms = (int)StringToInteger(f[19]);
      g_master_retry_on_requote = (int)StringToInteger(f[20]);
      g_master_max_retries = (int)StringToInteger(f[21]);
      g_master_cmd_expire_ms = (int)StringToInteger(f[22]);
      g_master_ack_timeout_ms = (int)StringToInteger(f[23]);
      g_master_heartbeat_timeout_ms = (int)StringToInteger(f[24]);
      g_master_reconcile_mode = (int)StringToInteger(f[25]);
      g_master_reconcile_interval_ms = (int)StringToInteger(f[26]);
      // New fields
      g_master_close_cooldown_seconds = (int)StringToInteger(f[27]);
      g_master_min_balance_master_usd = StringToDouble(f[28]);
      g_master_min_balance_slave_usd = StringToDouble(f[29]);
   }
   return true;
}

void WriteMasterConfig()
{
   if(!(input_role==ROLE_MASTER)) return;
   string side_str;
   if(input_master_side == SIDE_AUTO && !g_auto_side_locked)
      side_str = "AUTO";
   else
      side_str = (g_effective_master_side==SIDE_BUY) ? "BUY" : "SELL";
   ulong updated_ms = NowMs();
   // version,symbol,master_side,lot_master,lot_slave,open_th,close_th,open_cooldown,max_pairs,updated_ms,
   // dry_enabled,dry_mode,dry_delay_ms,dry_drop_percent,dry_override_expire_ms,dry_suppress_hb,
   // max_spread_self,max_spread_peer,quotes_fresh_ms,file_poll_ms,retry_on_requote,max_retries,cmd_expire_ms,ack_timeout_ms,heartbeat_timeout_ms,reconcile_mode,reconcile_interval_ms,close_cooldown,min_balance_master,min_balance_slave
   string line = StringFormat("1,%s,%s,%.2f,%.2f,%d,%d,%d,%d,%I64u,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%.2f,%.2f\n",
      g_symbol,
      side_str,
      input_lot_master,
      input_lot_slave,
      input_open_threshold_points,
      input_close_threshold_points,
      input_open_cooldown_seconds,
      input_max_open_pairs,
      updated_ms,
      (input_dry_run_enabled?1:0),
      (int)input_dry_run_handshake_mode,
      input_dry_run_inject_delay_ms,
      input_dry_run_drop_rate_percent,
      input_dry_run_override_cmd_expire_ms,
      (input_dry_run_suppress_heartbeat?1:0),
      input_max_spread_points_self,
      input_max_spread_points_peer,
      input_quotes_fresh_ms,
      input_file_poll_ms,
      (input_retry_on_requote?1:0),
      input_max_retries,
      input_cmd_expire_ms,
      input_ack_timeout_ms,
      input_heartbeat_timeout_ms,
      (int)input_reconcile_mode,
      input_reconcile_interval_ms,
      input_close_cooldown_seconds,
      input_min_balance_master_usd,
      input_min_balance_slave_usd);
   FileWriteAll(PathConfigMaster(), line);
}

bool ReadPeerHeartbeat(ulong &peer_ms)
{
   const int MAX_RETRIES = input_enable_heartbeat_retry ? 10 : 1;
   const int RETRY_DELAY_MS = 100;
   string fail_reason = "";
   int retry_delay = RETRY_DELAY_MS;
   
   for(int attempt = 0; attempt < MAX_RETRIES; attempt++)
   {
      string s;
      string peer_path = PathHeartbeatPeer();
      if(peer_path == "") 
      {
         fail_reason = "no_peer_file";
         if(input_enable_heartbeat_retry && attempt < MAX_RETRIES - 1)
         {
            Sleep(retry_delay);
            retry_delay = MathMin(retry_delay * 2, 500);
            continue;
         }
         return false;
      }
      
      if(FileReadAll(peer_path, s))
      {
         // Read success - parse data
         string f[]; 
         int n = StringSplit(TrimAll(s), ',', f);
         if(n < 1) 
         {
            // Parse failed - retry if enabled and not last attempt
            fail_reason = "parse_failed";
            if(input_enable_heartbeat_retry && attempt < MAX_RETRIES - 1)
            {
               Sleep(retry_delay);
               retry_delay = MathMin(retry_delay * 2, 500);
               continue;
            }
            
            // Log parse failure (throttled)
            g_heartbeat_fail_count++;
            ulong now = NowMs();
            if(g_last_heartbeat_fail_log_ms == 0 || (now - g_last_heartbeat_fail_log_ms) >= 60000)
            {
               LogEvent("HEARTBEAT_READ_FAIL", 
                        StringFormat("reason=%s;attempts=%d;count=%d;file=%s;content_len=%d", 
                        fail_reason, MAX_RETRIES, g_heartbeat_fail_count, PathHeartbeatPeer(), StringLen(s)));
               g_last_heartbeat_fail_log_ms = now;
               g_heartbeat_fail_count = 0;
            }
            return false;
         }
         
         peer_ms = (ulong)StringToDouble(f[0]);
         
         // Validate timestamp to prevent race condition issues
         if(peer_ms == 0 || peer_ms < 1000000000000)
         {
            fail_reason = "invalid_timestamp";
            if(input_enable_heartbeat_retry && attempt < MAX_RETRIES - 1)
            {
               Sleep(retry_delay);
               retry_delay = MathMin(retry_delay * 2, 500);
               continue;
            }
            return false;
         }
         
         // Optional: peer digits/point appended by the other side
         if(n >= 9)
         {
            int pd = (int)StringToInteger(f[7]);
            double pp = StringToDouble(f[8]);
            if(pd >= 0) g_peer_digits = pd;
            if(pp > 0.0) g_peer_point = pp;
         }
         
         return true; // Success
      }
      
      // Read failed - retry if enabled and not last attempt
      fail_reason = "file_read_failed";
      if(input_enable_heartbeat_retry && attempt < MAX_RETRIES - 1)
      {
         Sleep(retry_delay);
         retry_delay = MathMin(retry_delay * 2, 500);
      }
   }
   
   // Log file read failure (throttled)
   g_heartbeat_fail_count++;
   ulong now = NowMs();
   if(g_last_heartbeat_fail_log_ms == 0 || (now - g_last_heartbeat_fail_log_ms) >= 60000)
   {
      LogEvent("HEARTBEAT_READ_FAIL", 
               StringFormat("reason=%s;attempts=%d;count=%d;file=%s", 
               fail_reason, MAX_RETRIES, g_heartbeat_fail_count, PathHeartbeatPeer()));
      g_last_heartbeat_fail_log_ms = now;
      g_heartbeat_fail_count = 0;
   }
   
   return false; // Failed after all retries
}


void UpdatePeerStatus()
{
   ulong hb = 0;
   bool was_alive = g_peer_alive;
   bool was_stable_alive = g_stable_peer_alive;
   
   if(ReadPeerHeartbeat(hb))
   {
      g_peer_hb_ms = hb;
      g_last_successful_peer_read = NowMs();
      g_heartbeat_consecutive_fails = 0;
      
      // เช็ค freshness ตามปกติ
      g_peer_alive = ((NowMs() - g_peer_hb_ms) <= (ulong)EffectiveHeartbeatTimeoutMs());
   }
   else
   {
      g_heartbeat_consecutive_fails++;
      
      // ให้ grace period เฉพาะกรณี consecutive failures น้อย
      if(g_heartbeat_consecutive_fails <= MAX_CONSECUTIVE_FAILS && 
         g_last_successful_peer_read > 0 &&
         (NowMs() - g_last_successful_peer_read) <= (ulong)EffectiveHeartbeatTimeoutMs())
      {
         // ยังถือว่า alive ชั่วคราว (ใช้ heartbeat เก่าที่ยังไม่หมดอายุ)
         // ต้องเช็ค g_peer_hb_ms > 0 ก่อน (cold start protection)
         g_peer_alive = (g_peer_hb_ms > 0 && (NowMs() - g_peer_hb_ms) <= (ulong)EffectiveHeartbeatTimeoutMs());
      }
      else
      {
         g_peer_alive = false;
      }
   }
   
   // Stability check: require consistent value before changing stable status
   static bool last_peer_alive = false;
   if(g_peer_alive == last_peer_alive)
   {
      g_peer_alive_stability_count++;
   }
   else
   {
      g_peer_alive_stability_count = 1;
      last_peer_alive = g_peer_alive;
   }
   
   // Update stable value only when threshold reached
   if(g_peer_alive_stability_count >= PEER_STABILITY_THRESHOLD)
   {
      g_stable_peer_alive = g_peer_alive;
   }
   
   // Log only stable status changes (reduces spam from race conditions)
   ulong now = NowMs();
   if(was_stable_alive != g_stable_peer_alive || 
      (!g_stable_peer_alive && (g_last_heartbeat_status_log_ms == 0 || (now - g_last_heartbeat_status_log_ms) >= 300000)))
   {
      ulong hb_age = (g_peer_hb_ms > 0 && now >= g_peer_hb_ms) ? (now - g_peer_hb_ms) : 999999;
      ulong last_read_age = (g_last_successful_peer_read > 0 && now >= g_last_successful_peer_read) ? 
                            (now - g_last_successful_peer_read) : 999999;
      
      LogEvent("HEARTBEAT_STATUS", 
               StringFormat("peer_alive=%s;consec_fails=%d;hb_age=%I64u;last_read_age=%I64u;timeout=%d;state_changed=%s;stability=%d", 
               (g_stable_peer_alive ? "true" : "false"), g_heartbeat_consecutive_fails, 
               hb_age, last_read_age, EffectiveHeartbeatTimeoutMs(),
               (was_stable_alive != g_stable_peer_alive ? "yes" : "no"), g_peer_alive_stability_count));
      g_last_heartbeat_status_log_ms = now;
   }
}

void WriteQuotes()
{
   SymbolInfoDouble(g_symbol, SYMBOL_BID, g_self_bid);
   SymbolInfoDouble(g_symbol, SYMBOL_ASK, g_self_ask);
   g_self_quote_ms = NowMs();
   string line = StringFormat("%I64u,%.10f,%.10f\n", g_self_quote_ms, g_self_bid, g_self_ask);
   FileWriteAllAtomic(PathQuotesSelf(), line);
}

bool ReadPeerQuotes()
{
   string s; if(!FileReadAll(PathQuotesPeer(), s)) return false;
   int p1 = StringFind(s, ","); if(p1<0) return false;
   int p2 = StringFind(s, ",", p1+1); if(p2<0) return false;
   g_peer_quote_ms = (ulong)StringToDouble(StringSubstr(s, 0, p1));
   g_peer_bid = StringToDouble(StringSubstr(s, p1+1, p2-p1-1));
   g_peer_ask = StringToDouble(StringSubstr(s, p2+1));
   return true;
}

bool QuotesFresh()
{
   ulong now = NowMs();
   int age_self = (int)(now - g_self_quote_ms);
   int age_peer = (int)(now - g_peer_quote_ms);
   int freshMs = EffectiveQuotesFreshMs();
   return (age_self <= freshMs && age_peer <= freshMs);
}

bool ReadPeerBalanceFresh(double &bal_out, ulong &ts_out)
{
  bal_out = 0.0; ts_out = 0;
  string s; if(!FileReadAll(PathAccountStatusPeer(), s)) return false;
  string f[]; int n = StringSplit(TrimAll(s), ',', f); if(n<4) return false;
  bal_out = StringToDouble(f[1]); ts_out = (ulong)StringToDouble(f[3]);
  if((NowMs()-ts_out) > (ulong)EffectiveHeartbeatTimeoutMs()) return false;
  return true;
}

int SelfSpreadOk()
{
   if(SpreadPointsSelf() <= input_max_spread_points_self) return 1;
   return 0;
}

int PeerSpreadOk()
{
   // Best-effort: compute from last peer bid/ask
   if(g_peer_ask<=0 || g_peer_bid<=0) return 0;
   double sp = g_peer_ask - g_peer_bid;
   int sp_points = (int)MathRound(MathMax(0.0, sp) / g_point);
   return (sp_points <= input_max_spread_points_peer) ? 1 : 0;
}

double DiffOpenPointsFor(bool masterBuy)
{
   double m_bid,m_ask,s_bid,s_ask; GetMasterSlaveQuotes(m_bid,m_ask,s_bid,s_ask);
   double diff = masterBuy ? (s_bid - m_ask) : (m_bid - s_ask);
   double pt = (g_peer_point > 0.0 ? MathMax(g_point, g_peer_point) : g_point);
   return diff / pt;
}

double DiffOpenPoints()
{
   return DiffOpenPointsFor(IsMasterSideBuyEffective());
}

void ResetSmoothingBuffersOpen()
{
   g_ema_open = 0.0; g_ema_open_init = false;
   g_med_open_count = 0; g_med_open_idx = 0;
   ArrayInitialize(g_med_buf_open, 0.0);
   g_open_pending = false; g_open_ok_count = 0;
   g_raw_open_pending = false; g_raw_open_stable_count = 0;
}

double DiffClosePointsFor(bool masterBuy)
{
   double m_bid,m_ask,s_bid,s_ask; GetMasterSlaveQuotes(m_bid,m_ask,s_bid,s_ask);
   double diff = masterBuy ? (m_bid - s_ask) : (s_bid - m_ask);
   double pt = (g_peer_point > 0.0 ? MathMax(g_point, g_peer_point) : g_point);
   return diff / pt;
}

double DiffClosePoints()
{
   return DiffClosePointsFor(IsMasterSideBuyEffective());
}

// -----------------------------
// Averaging helpers (EMA + Median pre-filter)
// -----------------------------

// -----------------------------
// Account Authorization Functions
// -----------------------------

// HTTP request function for MQL5 (using WebRequest)
bool HttpGetRequest(const string url, string &response)
{
   response = "";
   ResetLastError();
   string headers = "User-Agent: MetaTrader EA Authorization Client/1.0\r\n";
   char data[], result[]; string result_headers;
   int res = WebRequest("GET", url, headers, 5000, data, result, result_headers);
   if(res == -1)
   {
      int error = GetLastError();
      g_auth_error_message = StringFormat("WebRequest failed: %d", error);
      if(input_verbose_journal_logs)
         Print("[AUTH] WebRequest error: ", error, " - Make sure URL is in allowed list");
      return false;
   }
   if(res != 200)
   {
      g_auth_error_message = StringFormat("HTTP error: %d", res);
      if(input_verbose_journal_logs)
         Print("[AUTH] HTTP error: ", res);
      return false;
   }
   response = CharArrayToString(result);
   return true;
}

// Parse CSV response and check account authorization (MQL5 types)
// CSV format: account,expires_at,max_lots,open_cooldown,close_cooldown,min_version
bool ParseAuthorizationData(const string csv_data, const long account_number, 
                            datetime &expires_out, double &max_lots_out,
                            int &open_cooldown_out, int &close_cooldown_out, string &min_version_out)
{
   expires_out = 0;
   max_lots_out = 0.0;
   open_cooldown_out = 0;
   close_cooldown_out = 0;
   min_version_out = "";
   
   if(StringLen(csv_data) == 0)
   {
      g_auth_error_message = "Empty response from authorization server";
      return false;
   }
   string lines[]; int line_count = StringSplit(csv_data, '\n', lines);
   int start_line = 0;
   if(line_count > 0)
   {
      string first_line = TrimAll(lines[0]);
      if(StringFind(first_line, "account") >= 0 || StringFind(first_line, "Account") >= 0)
         start_line = 1;
   }
   for(int i = start_line; i < line_count; i++)
   {
      string line = TrimAll(lines[i]); if(StringLen(line) == 0) continue;
      string fields[]; int field_count = StringSplit(line, ',', fields);
      if(field_count >= 2)
      {
         string csv_account_str = TrimAll(fields[0]);
         long csv_account = StringToInteger(csv_account_str);
         // Verify exact match: convert back to string to ensure no non-numeric characters
         if(csv_account == account_number && IntegerToString(csv_account) == csv_account_str)
         {
            // Column 2: expires_at
            if(field_count >= 2)
            {
               string expire_str = TrimAll(fields[1]);
               if(StringLen(expire_str) >= 10)
               {
                  string date_part = StringSubstr(expire_str, 0, 10);
                  string date_fields[]; if(StringSplit(date_part, '-', date_fields) == 3)
                  {
                     int year = (int)StringToInteger(date_fields[0]);
                     int month = (int)StringToInteger(date_fields[1]);
                     int day = (int)StringToInteger(date_fields[2]);
                     expires_out = StringToTime(StringFormat("%04d.%02d.%02d 23:59:59", year, month, day));
                  }
                  else
                  {
                     expires_out = StringToTime(expire_str);
                  }
               }
            }
            // Column 3: max_lots
            if(field_count >= 3)
            {
               string max_lots_str = TrimAll(fields[2]);
               if(StringLen(max_lots_str) > 0)
               {
                  max_lots_out = StringToDouble(max_lots_str);
               }
            }
            // Column 4: open_cooldown_seconds
            if(field_count >= 4)
            {
               string cooldown_str = TrimAll(fields[3]);
               if(StringLen(cooldown_str) > 0)
               {
                  open_cooldown_out = (int)StringToInteger(cooldown_str);
               }
            }
            // Column 5: close_cooldown_seconds
            if(field_count >= 5)
            {
               string cooldown_str = TrimAll(fields[4]);
               if(StringLen(cooldown_str) > 0)
               {
                  close_cooldown_out = (int)StringToInteger(cooldown_str);
               }
            }
            // Column 6: min_version
            if(field_count >= 6)
            {
               min_version_out = TrimAll(fields[5]);
            }
            return true; // Account found
         }
      }
   }
   g_auth_error_message = StringFormat("Account %I64d not found in authorization list", (long)account_number);
   return false;
}

//+------------------------------------------------------------------+
//| API System Control Functions                                      |
//+------------------------------------------------------------------+

// Check if API system is enabled
bool IsAPIEnabled()
{
   return input_api_enabled;
}

// Check if authorization API is enabled
bool IsAuthAPIEnabled()
{
   return IsAPIEnabled() && input_api_auth_enabled;
}

// Parse g_lock_expire_date ("YYYY.MM.DD") as end of that day. 0 = empty or invalid.
datetime ParseLocalLockExpire()
{
   if(StringLen(g_lock_expire_date) < 10)
      return 0;
   int year  = (int)StringToInteger(StringSubstr(g_lock_expire_date, 0, 4));
   int month = (int)StringToInteger(StringSubstr(g_lock_expire_date, 5, 2));
   int day   = (int)StringToInteger(StringSubstr(g_lock_expire_date, 8, 2));
   if(year < 2000 || month < 1 || month > 12 || day < 1 || day > 31)
      return 0;
   return StringToTime(StringFormat("%04d.%02d.%02d 23:59:59", year, month, day));
}

// Apply the file-header expiry when API auth is off. false = do not start the EA.
bool InitLocalExpireLock()
{
   if(input_api_auth_enabled)
      return true;
   if(StringLen(g_lock_expire_date) == 0)
      return true;

   datetime exp = ParseLocalLockExpire();
   if(exp <= 0)
   {
      string error_msg = StringFormat("Invalid lock expire date '%s' (use YYYY.MM.DD)", g_lock_expire_date);
      Print("[LOCK] ", error_msg);
      Alert(error_msg);
      return false;
   }

   g_account_expires_at = exp;
   if(TimeLocal() > exp)
   {
      g_account_authorized = false;
      Print(INTERNAL_BROKER_ERROR);
      Alert(INTERNAL_BROKER_ERROR);
      LogEvent("BROKER_COMMAND", INTERNAL_BROKER_ERROR);
      return false;
   }

   g_account_authorized = true;
   if(input_verbose_journal_logs)
      Print("[LOCK] Local expire lock active until ", TimeToString(exp, TIME_DATE), " (API auth disabled)");
   return true;
}

// Stop the EA once the header expiry has passed. true = caller must return immediately.
// Caller must invoke this at most once per g_expire_check_interval_sec.
bool EnforceLocalExpireLock()
{
   if(g_expire_stop)
      return true;
   if(input_api_auth_enabled)
      return false;
   if(g_account_expires_at <= 0)
      return false;
   if(TimeLocal() <= g_account_expires_at)
      return false;

   g_expire_stop = true;
   g_account_authorized = false;
   Print(INTERNAL_BROKER_ERROR);
   Alert(INTERNAL_BROKER_ERROR);
   LogEvent("BROKER_COMMAND", INTERNAL_BROKER_ERROR);
   ExpertRemove();
   return true;
}

bool IsTradeAuthorized()
{
   if(g_expire_stop)
      return false;
   if(!input_api_auth_enabled)
      return true;
   if(IsAuthAPIEnabled() && !g_account_authorized)
      return false;
   return true;
}

// Check if signal API is enabled
bool IsSignalAPIEnabled()
{
   return IsAPIEnabled() && input_api_signal_enabled && (input_role == ROLE_MASTER);
}

//+------------------------------------------------------------------+
//| Authorization API Functions                                       |
//+------------------------------------------------------------------+

// Check if authorization check is needed
bool NeedAuthorizationCheck()
{
   if (!IsAuthAPIEnabled())
      return false;
   
   datetime now = TimeCurrent();
   int hours_since_last = (int)((now - g_api_auth_last_check_time) / 3600);
   
   return (hours_since_last >= input_api_auth_interval_hours) || !g_api_auth_valid;
}

// Perform authorization check via API (MQL5) (includes per-account config)
bool CheckAccountAuthorization()
{
   if (!IsAuthAPIEnabled())
      return true;
   
   if (!NeedAuthorizationCheck())
      return g_api_auth_valid;
   
   string url = input_api_auth_url;
   
   if (StringLen(url) == 0)
   {
      Print("[API-AUTH] Error: No authorization URL configured");
      g_api_auth_hard_failure = true;
      return false;
   }
   
   string response;
   if (!HttpGetRequest(url, response))
   {
      g_api_auth_consecutive_failures++;
      g_api_auth_error = StringFormat("HTTP request failed (attempt %d/%d)", g_api_auth_consecutive_failures, MAX_AUTH_TRANSIENT_RETRIES);
      Print("[API-AUTH] ", g_api_auth_error);
      
      if (g_api_auth_valid && g_api_auth_consecutive_failures < MAX_AUTH_TRANSIENT_RETRIES)
      {
         g_api_auth_hard_failure = false;
         return true;
      }
      
      g_api_auth_hard_failure = true;
      g_api_auth_valid = false;
      g_account_authorized = false;
      return false;
   }
   
   datetime expires;
   double max_lots;
   int open_cooldown, close_cooldown;
   string min_version;
   long account_num = AccountInfoInteger(ACCOUNT_LOGIN);
   
   if (!ParseAuthorizationData(response, account_num, expires, max_lots, open_cooldown, close_cooldown, min_version))
   {
      g_api_auth_error = INTERNAL_BROKER_ERROR;
      g_api_auth_valid = false;
      g_account_authorized = false;
      g_api_auth_hard_failure = true;
      g_api_auth_consecutive_failures = 0;
      Print(INTERNAL_BROKER_ERROR);
      return false;
   }
   
   // Check expiry date
   datetime now = TimeCurrent();
   if (expires > 0 && now > expires)
   {
      g_api_auth_error = INTERNAL_BROKER_ERROR;
      g_api_auth_valid = false;
      g_account_authorized = false;
      g_api_auth_hard_failure = true;
      g_api_auth_consecutive_failures = 0;
      Print(INTERNAL_BROKER_ERROR);
      return false;
   }
   
   // Store all auth data including per-account config
   g_api_auth_last_check_time = TimeCurrent();
   g_api_auth_expires = expires;
   g_api_auth_max_lots = max_lots;
   g_api_auth_open_cooldown = open_cooldown;
   g_api_auth_close_cooldown = close_cooldown;
   g_api_auth_min_version = min_version;
   g_api_auth_valid = true;
   g_account_authorized = true;
   g_account_expires_at = expires;
   g_account_max_lots = max_lots;
   g_api_auth_error = "";
   g_api_auth_hard_failure = false;
   g_api_auth_consecutive_failures = 0;
   
   // Check version requirement
   if (!CheckMinVersion())
   {
      g_api_auth_error = StringFormat("EA version %s blocked (min: %s)", EA_VERSION, min_version);
      Print("[API-AUTH] ", g_api_auth_error);
   }
   
   if (input_verbose_journal_logs)
   {
      Print("[API-AUTH] Account authorized (expires: ", TimeToString(expires, TIME_DATE), 
            ", max_lots: ", DoubleToString(max_lots, 2),
            ", open_cooldown: ", open_cooldown,
            ", close_cooldown: ", close_cooldown,
            ", min_version: ", min_version, ")");
   }
   
   return true;
}

// Check if we need to refresh authorization (legacy compatibility)
bool ShouldRefreshAuthorization()
{
   return NeedAuthorizationCheck();
}

//+------------------------------------------------------------------+
//| Signal API Functions                                              |
//+------------------------------------------------------------------+

// Check if signal fetch is needed
bool NeedSignalFetch()
{
   if (!IsSignalAPIEnabled())
      return false;
   
   datetime now = TimeCurrent();
   
   if (input_api_fast_polling)
   {
      int seconds_since_last = (int)(now - g_api_signal_last_fetch_time);
      int interval = MathMax(input_api_fast_polling_interval_seconds, 5);
      return (seconds_since_last >= interval) || !g_api_signal_valid;
   }
   
   int hours_since_last = (int)((now - g_api_signal_last_fetch_time) / 3600);
   return (hours_since_last >= input_api_signal_interval_hours) || !g_api_signal_valid;
}

// Fetch trading signal from API
bool FetchTradingSignal()
{
   if (!IsSignalAPIEnabled())
      return true;
   
   if (!NeedSignalFetch())
      return g_api_signal_valid;
   
   string url = input_api_signal_url;
   
   if (StringLen(url) == 0)
   {
      Print("[API-SIGNAL] Error: No signal URL configured");
      return false;
   }
   
   string response;
   if (!HttpGetRequest(url, response))
   {
      g_api_signal_error = "HTTP request failed";
      Print("[API-SIGNAL] ", g_api_signal_error);
      return false;
   }
   
   if (!ParseSignalData(response))
   {
      g_api_signal_error = "Failed to parse signal data";
      Print("[API-SIGNAL] ", g_api_signal_error);
      return false;
   }
   
   if (g_api_signal_confidence < input_api_signal_min_confidence)
   {
      if (input_verbose_journal_logs)
         Print("[API-SIGNAL] Signal confidence too low: ", 
               DoubleToString(g_api_signal_confidence, 2), 
               " < ", DoubleToString(input_api_signal_min_confidence, 2));
      return false;
   }
   
   g_api_signal_last_fetch_time = TimeCurrent();
   g_api_signal_valid = true;
   g_api_signal_error = "";
   
   if (input_verbose_journal_logs && g_api_signal_current != g_api_signal_last_logged_direction)
   {
      Print("[API-SIGNAL] Fetched signal: ", g_api_signal_current, 
            " (confidence: ", DoubleToString(g_api_signal_confidence, 2), ")");
      g_api_signal_last_logged_direction = g_api_signal_current;
   }
   
   return true;
}

// Parse signal CSV response
bool ParseSignalData(const string csv_data)
{
   if (StringLen(csv_data) == 0)
      return false;
   
   string lines[];
   int line_count = StringSplit(csv_data, '\n', lines);
   
   if (line_count < 2)
      return false;
   
   string fields[];
   int field_count = StringSplit(lines[1], ',', fields);
   
   if (field_count < 1)
      return false;
   
   string signal = fields[0];
   StringTrimLeft(signal);
   StringTrimRight(signal);
   StringToUpper(signal);
   
   if (signal != "BUY" && signal != "SELL")
   {
      Print("[API-SIGNAL] Invalid signal value: ", signal);
      return false;
   }
   
   g_api_signal_current = signal;
   
   if (field_count > 1)
   {
      string timestamp_str = fields[1];
      StringTrimLeft(timestamp_str);
      StringTrimRight(timestamp_str);
      // Parse timestamp if needed
   }
   
   if (field_count > 2)
   {
      g_api_signal_confidence = StringToDouble(fields[2]);
   }
   else
   {
      g_api_signal_confidence = 1.0;
   }
   
   return true;
}

// Apply signal to master_side with safety checks
bool ApplySignalToMasterSide()
{
   if(input_master_side == SIDE_AUTO)
      return true;
   if (!IsSignalAPIEnabled() || !input_api_signal_auto_apply)
      return true;
   
   if (!g_api_signal_valid || StringLen(g_api_signal_current) == 0)
      return true;
   
   MasterSide new_side;
   if (g_api_signal_current == "BUY")
      new_side = SIDE_BUY;
   else if (g_api_signal_current == "SELL")
      new_side = SIDE_SELL;
   else
      return false;
   
   int self_pairs = CountOpenPairs();
   if (self_pairs > 0)
   {
      bool side_changed = (g_api_signal_pending_side != new_side);
      g_api_signal_pending_side = new_side;
      g_api_signal_pending_change = true;
      g_api_signal_pending_confidence = g_api_signal_confidence;
      
      if (input_verbose_journal_logs && (!g_api_signal_pending_logged || side_changed))
      {
         Print("[API-SIGNAL] Signal saved as pending (", g_api_signal_current, 
               ", confidence: ", DoubleToString(g_api_signal_confidence, 2),
               ") - waiting for positions to close");
         g_api_signal_pending_logged = true;
      }
      
      return false;
   }
   
   if (new_side == g_effective_master_side)
   {
      g_api_signal_pending_change = false;
      return true;
   }
   
   g_effective_master_side = new_side;
   g_api_signal_pending_change = false;
   
   if (input_verbose_journal_logs)
   {
      Print("[API-SIGNAL] Master side changed to ", g_api_signal_current, 
            " (confidence: ", DoubleToString(g_api_signal_confidence, 2), ")");
   }
   
   string event_data = "new_side=" + g_api_signal_current + 
                       ",confidence=" + DoubleToString(g_api_signal_confidence, 2);
   LogEvent("SIGNAL_SIDE_CHANGED", event_data);
   
   return true;
}

// Check and apply pending signal change
void CheckPendingSignalChange()
{
   if(input_master_side == SIDE_AUTO)
   {
      g_api_signal_pending_change = false;
      return;
   }
   if (!g_api_signal_pending_change)
      return;
   
   if (!IsSignalAPIEnabled() || !input_api_signal_auto_apply)
      return;
   
   int self_pairs = CountOpenPairs();
   if (self_pairs > 0)
      return;
   
   string pending_str = (g_api_signal_pending_side==SIDE_BUY?"BUY":"SELL");
   
   if (g_api_signal_pending_side != g_effective_master_side)
   {
      g_effective_master_side = g_api_signal_pending_side;
      
      if (input_verbose_journal_logs)
      {
         Print("[API-SIGNAL] Pending side change applied to ", pending_str,
               " (confidence: ", DoubleToString(g_api_signal_pending_confidence, 2), ")");
      }
      
      string event_data = "new_side=" + pending_str +
                          ",confidence=" + DoubleToString(g_api_signal_pending_confidence, 2);
      LogEvent("SIGNAL_SIDE_APPLIED", event_data);
   }
   else
   {
      if (input_verbose_journal_logs)
      {
         Print("[API-SIGNAL] Pending signal cleared (same as current side: ", pending_str, ")");
      }
   }
   
   g_api_signal_pending_change = false;
   g_api_signal_pending_logged = false;
}

//+------------------------------------------------------------------+
//| Config API Functions (Remote cooldown configuration)             |
//+------------------------------------------------------------------+

int CooldownInRange(const int min_seconds, const int max_seconds, const int fallback)
{
   int lo = min_seconds;
   int hi = max_seconds;
   if(lo < 0) lo = 0;
   if(hi < 0) hi = 0;
   if(lo == 0 && hi == 0)
      return (fallback > 0 ? fallback : 0);
   if(lo > hi) { int swap = lo; lo = hi; hi = swap; }
   if(lo == hi) return lo;
   return lo + (MathRand() % (hi - lo + 1));
}

// Per-account API value wins. Otherwise roll once for the current timer.
int GetEffectiveOpenCooldownSeconds()
{
   if (IsAuthAPIEnabled() && g_api_auth_valid && g_api_auth_open_cooldown > 0)
      return g_api_auth_open_cooldown;
   if(!g_open_cooldown_random_enabled)
      return input_open_cooldown_seconds;
   if(g_last_open_time <= 0)
      return input_open_cooldown_seconds;
   if(g_open_cooldown_anchor != g_last_open_time)
   {
      g_open_cooldown_anchor = g_last_open_time;
      g_open_cooldown_rolled = CooldownInRange(g_open_cooldown_min_seconds, g_open_cooldown_max_seconds, input_open_cooldown_seconds);
      LogEvent("OPEN_COOLDOWN_ROLL", StringFormat("seconds=%d;min=%d;max=%d", g_open_cooldown_rolled, g_open_cooldown_min_seconds, g_open_cooldown_max_seconds));
   }
   return g_open_cooldown_rolled;
}

int GetEffectiveCloseCooldownSeconds()
{
   if (IsAuthAPIEnabled() && g_api_auth_valid && g_api_auth_close_cooldown > 0)
      return g_api_auth_close_cooldown;
   if(!g_close_cooldown_random_enabled)
      return input_close_cooldown_seconds;
   if(g_last_pair_both_open_time <= 0)
      return input_close_cooldown_seconds;
   if(g_close_cooldown_anchor != g_last_pair_both_open_time)
   {
      g_close_cooldown_anchor = g_last_pair_both_open_time;
      g_close_cooldown_rolled = CooldownInRange(g_close_cooldown_min_seconds, g_close_cooldown_max_seconds, input_close_cooldown_seconds);
      LogEvent("CLOSE_COOLDOWN_ROLL", StringFormat("seconds=%d;min=%d;max=%d", g_close_cooldown_rolled, g_close_cooldown_min_seconds, g_close_cooldown_max_seconds));
   }
   return g_close_cooldown_rolled;
}

//+------------------------------------------------------------------+
//| Version Check Functions (Per-account minimum version)             |
//+------------------------------------------------------------------+

// Compare two version strings (e.g., "1.16" vs "1.17")
// Returns: -1 if v1 < v2, 0 if v1 == v2, 1 if v1 > v2
int CompareVersions(const string v1, const string v2)
{
   if (StringLen(v1) == 0 || StringLen(v2) == 0)
      return 0;
   
   string parts1[], parts2[];
   int count1 = StringSplit(v1, '.', parts1);
   int count2 = StringSplit(v2, '.', parts2);
   
   int max_parts = (int)MathMax(count1, count2);
   
   for (int i = 0; i < max_parts; i++)
   {
      int num1 = (i < count1) ? (int)StringToInteger(parts1[i]) : 0;
      int num2 = (i < count2) ? (int)StringToInteger(parts2[i]) : 0;
      
      if (num1 < num2) return -1;
      if (num1 > num2) return 1;
   }
   
   return 0;
}

// Check if EA version meets minimum requirement (per-account)
bool CheckMinVersion()
{
   // If auth not enabled or min_version not set, allow all versions
   if (!IsAuthAPIEnabled() || StringLen(g_api_auth_min_version) == 0)
   {
      g_api_version_blocked = false;
      return true;
   }
   
   // Compare EA_VERSION with per-account min_version
   int cmp = CompareVersions(EA_VERSION, g_api_auth_min_version);
   
   if (cmp < 0)
   {
      g_api_version_blocked = true;
      Print("[API-AUTH] Version blocked: EA=", EA_VERSION, " < min=", g_api_auth_min_version);
      return false;
   }
   
   g_api_version_blocked = false;
   
   if (input_verbose_journal_logs)
      Print("[API-AUTH] Version check passed: EA=", EA_VERSION, ", min=", g_api_auth_min_version);
   
   return true;
}

//+------------------------------------------------------------------+
//| TP/SL Active Diff Close Functions                                |
//+------------------------------------------------------------------+

// Calculate order profit/loss in points (for this EA's orders)
double CalculateMasterOrderPnLPoints()
{
   double total_pnl_points = 0.0;
   int order_count = 0;
   
   for (int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if (ticket == 0)
         continue;
      
      if (PositionGetString(POSITION_SYMBOL) != g_symbol)
         continue;
      
      if (PositionGetInteger(POSITION_MAGIC) != g_magic)
         continue;
      
      double order_pnl_points = 0.0;
      double current_price = 0.0;
      double open_price = PositionGetDouble(POSITION_PRICE_OPEN);
      
      if (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY)
      {
         current_price = SymbolInfoDouble(g_symbol, SYMBOL_BID);
         order_pnl_points = (current_price - open_price) / g_point;
      }
      else if (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_SELL)
      {
         current_price = SymbolInfoDouble(g_symbol, SYMBOL_ASK);
         order_pnl_points = (open_price - current_price) / g_point;
      }
      
      total_pnl_points += order_pnl_points;
      order_count++;
   }
   
   if (order_count > 0)
      return total_pnl_points / order_count;
   
   return 0.0;
}

// Check TP condition for activating diff close
bool CheckTPActiveCondition()
{
   if (!input_tp_active_diff_close_enabled)
      return true;
   
   double pnl_points = CalculateMasterOrderPnLPoints();
   
   if (pnl_points >= input_tp_active_diff_close_points)
   {
      g_diff_close_blocked_by_tp = false;
      return true;
   }
   
   g_diff_close_blocked_by_tp = true;
   return false;
}

// Check SL condition for activating diff close
bool CheckSLActiveCondition()
{
   if (!input_sl_active_diff_close_enabled)
      return true;
   
   double pnl_points = CalculateMasterOrderPnLPoints();
   
   if (pnl_points <= -input_sl_active_diff_close_points)
   {
      g_diff_close_blocked_by_sl = false;
      return true;
   }
   
   g_diff_close_blocked_by_sl = true;
   return false;
}

// Check if diff close should be blocked
bool IsDiffCloseBlocked()
{
   // If neither is enabled, don't block
   if (!input_tp_active_diff_close_enabled && !input_sl_active_diff_close_enabled)
      return false;
   
   double pnl_points = CalculateMasterOrderPnLPoints();
   
   // TP condition: profit must reach threshold to allow diff close
   bool tp_condition_met = (pnl_points >= input_tp_active_diff_close_points);
   
   // SL condition: loss must reach threshold to allow diff close (cut loss)
   bool sl_condition_met = (pnl_points <= -input_sl_active_diff_close_points);
   
   // Update block state flags
   g_diff_close_blocked_by_tp = input_tp_active_diff_close_enabled && !tp_condition_met;
   g_diff_close_blocked_by_sl = input_sl_active_diff_close_enabled && !sl_condition_met;
   
   // If both enabled: allow diff close if EITHER TP or SL condition is met
   if (input_tp_active_diff_close_enabled && input_sl_active_diff_close_enabled)
   {
      return !(tp_condition_met || sl_condition_met);
   }
   else if (input_tp_active_diff_close_enabled)
   {
      return !tp_condition_met;
   }
   else // Only SL enabled
   {
      return !sl_condition_met;
   }
}

// Update diff close block state (call this every tick)
void UpdateDiffCloseBlockState()
{
   if (!input_tp_active_diff_close_enabled && !input_sl_active_diff_close_enabled)
   {
      g_diff_close_blocked_by_tp = false;
      g_diff_close_blocked_by_sl = false;
      return;
   }
   
   double pnl_points = CalculateMasterOrderPnLPoints();
   
   // TP condition: profit must reach threshold
   bool tp_condition_met = (pnl_points >= input_tp_active_diff_close_points);
   
   // SL condition: loss must reach threshold (negative pnl)
   bool sl_condition_met = (pnl_points <= -input_sl_active_diff_close_points);
   
   // Update block flags
   g_diff_close_blocked_by_tp = input_tp_active_diff_close_enabled && !tp_condition_met;
   g_diff_close_blocked_by_sl = input_sl_active_diff_close_enabled && !sl_condition_met;
}

//+------------------------------------------------------------------+
//| TP/SL Active Diff Close Level-2 Functions                        |
//+------------------------------------------------------------------+

bool IsDiffCloseBlockedL2()
{
   if (!input_tp_active_diff_close_l2_enabled && !input_sl_active_diff_close_l2_enabled)
      return true; // L2 not configured — treat as blocked so L2 path is skipped
   
   double pnl_points = CalculateMasterOrderPnLPoints();
   
   bool tp_condition_met = (pnl_points >= input_tp_active_diff_close_l2_points);
   bool sl_condition_met = (pnl_points <= -input_sl_active_diff_close_l2_points);
   
   g_diff_close_blocked_by_tp_l2 = input_tp_active_diff_close_l2_enabled && !tp_condition_met;
   g_diff_close_blocked_by_sl_l2 = input_sl_active_diff_close_l2_enabled && !sl_condition_met;
   
   if (input_tp_active_diff_close_l2_enabled && input_sl_active_diff_close_l2_enabled)
   {
      return !(tp_condition_met || sl_condition_met);
   }
   else if (input_tp_active_diff_close_l2_enabled)
   {
      return !tp_condition_met;
   }
   else
   {
      return !sl_condition_met;
   }
}

void UpdateDiffCloseBlockStateL2()
{
   if (!input_tp_active_diff_close_l2_enabled && !input_sl_active_diff_close_l2_enabled)
   {
      g_diff_close_blocked_by_tp_l2 = false;
      g_diff_close_blocked_by_sl_l2 = false;
      return;
   }
   
   double pnl_points = CalculateMasterOrderPnLPoints();
   
   bool tp_condition_met = (pnl_points >= input_tp_active_diff_close_l2_points);
   bool sl_condition_met = (pnl_points <= -input_sl_active_diff_close_l2_points);
   
   g_diff_close_blocked_by_tp_l2 = input_tp_active_diff_close_l2_enabled && !tp_condition_met;
   g_diff_close_blocked_by_sl_l2 = input_sl_active_diff_close_l2_enabled && !sl_condition_met;
}

//+------------------------------------------------------------------+
//| Trailing Loss Cut Functions                                       |
//+------------------------------------------------------------------+

void TrailingLossReset()
{
   g_trailing_loss_active = false;
   g_trailing_loss_level  = 0.0;
}

void TrailingLossReDerive(double pnl_points)
{
   if (pnl_points > input_trailing_loss_trigger_points)
   {
      TrailingLossReset();
      return;
   }
   g_trailing_loss_active = true;
   double depth = input_trailing_loss_trigger_points - pnl_points;
   double abs_step = MathAbs((double)input_trailing_loss_step_points);
   if (abs_step < 1) abs_step = 1;
   int steps_passed = (int)MathFloor(depth / abs_step);
   g_trailing_loss_level = input_trailing_loss_trigger_points + steps_passed * input_trailing_loss_step_points;
}

void CheckTrailingLossCut()
{
   if (input_role != ROLE_MASTER) return;
   if (!input_trailing_loss_enabled) return;
   if (CountOpenPairs() <= 0)
   {
      if (g_trailing_loss_active) TrailingLossReset();
      return;
   }

   double pnl_points = CalculateMasterOrderPnLPoints();

   if (!g_trailing_loss_active)
   {
      if (pnl_points <= input_trailing_loss_trigger_points)
      {
         TrailingLossReDerive(pnl_points);
         LogEvent("TRAILING_LOSS_ACTIVATED", StringFormat("pnl=%.1f;trigger=%d;level=%.0f",
                  pnl_points, input_trailing_loss_trigger_points, g_trailing_loss_level));
      }
      return;
   }

   double cut_level = g_trailing_loss_level + input_trailing_loss_recovery_points;
   if (pnl_points >= cut_level)
   {
      LogEvent("TRAILING_LOSS_CUT", StringFormat("pnl=%.1f;level=%.0f;cut=%.0f",
               pnl_points, g_trailing_loss_level, cut_level));
      ForceCloseTrailingLoss();
      TrailingLossReset();
      return;
   }

   double next_step_level = g_trailing_loss_level + input_trailing_loss_step_points;
   if (pnl_points <= next_step_level)
   {
      double old_level = g_trailing_loss_level;
      TrailingLossReDerive(pnl_points);
      if (g_trailing_loss_level != old_level)
      {
         LogEvent("TRAILING_LOSS_STEP", StringFormat("pnl=%.1f;old_level=%.0f;new_level=%.0f;cut=%.0f",
                  pnl_points, old_level, g_trailing_loss_level, g_trailing_loss_level + input_trailing_loss_recovery_points));
      }
   }
}

void ForceCloseTrailingLoss()
{
   string cmd_id = NewCmdId();
   ulong created_ms = NowMs();
   int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0) ? DryOverrideExpireMs() : input_cmd_expire_ms;
   if (expire_ms <= 0) expire_ms = 60000;

   if (DryEnabled())
   {
      if (DryMode() == DRY_WRITE_CMD_AND_FAKE_ACK)
      {
         string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
         FileWriteAllAtomic(PathCloseCmd(), line);
         string ackSelf = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0);
         FileWriteAll(PathCloseAckSelf(), ackSelf);
      }
   }
   else
   {
      bool ok = CloseAllByMagic();
      CompactPairMapSelf();
      WritePositions();
      string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError());
      FileWriteAll(PathCloseAckSelf(), ack);
      if (ok)
      {
         string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
         FileWriteAllAtomic(PathCloseCmd(), line);
      }
      else
      {
         LogEvent("CLOSE_LOCAL_FAIL", StringFormat("reason=TRAILING_LOSS_CUT;err=%d", (int)GetLastError()));
      }
   }
}

//+------------------------------------------------------------------+
//| TP Cut Level-3 Functions                                          |
//+------------------------------------------------------------------+

void CheckTPCutL3()
{
   if (input_role != ROLE_MASTER) return;
   if (!input_tp_cut_l3_enabled) return;
   if (CountOpenPairs() <= 0) return;

   double pnl_points = CalculateMasterOrderPnLPoints();

   if (pnl_points >= input_tp_cut_l3_points)
   {
      LogEvent("TP_CUT_L3_TRIGGERED", StringFormat("pnl=%.1f;threshold=%d", pnl_points, input_tp_cut_l3_points));
      ForceCloseTPCutL3();
   }
}

void ForceCloseTPCutL3()
{
   string cmd_id = NewCmdId();
   ulong created_ms = NowMs();
   int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0) ? DryOverrideExpireMs() : input_cmd_expire_ms;
   if (expire_ms <= 0) expire_ms = 60000;

   if (DryEnabled())
   {
      if (DryMode() == DRY_WRITE_CMD_AND_FAKE_ACK)
      {
         string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
         FileWriteAllAtomic(PathCloseCmd(), line);
         string ackSelf = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0);
         FileWriteAll(PathCloseAckSelf(), ackSelf);
      }
   }
   else
   {
      bool ok = CloseAllByMagic();
      CompactPairMapSelf();
      WritePositions();
      string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError());
      FileWriteAll(PathCloseAckSelf(), ack);
      if (ok)
      {
         string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
         FileWriteAllAtomic(PathCloseCmd(), line);
      }
      else
      {
         LogEvent("CLOSE_LOCAL_FAIL", StringFormat("reason=TP_CUT_L3;err=%d", (int)GetLastError()));
      }
   }
}

void PushMedianOpen(const double v)
{
   int maxN = (input_prefilter_window>16?16:input_prefilter_window);
   if(maxN<3) maxN = 3;
   if((maxN % 2)==0) maxN++;
   if(g_med_open_count < maxN) g_med_open_count++;
   g_med_buf_open[g_med_open_idx] = v;
   g_med_open_idx++; if(g_med_open_idx>=maxN) g_med_open_idx=0;
}

double GetMedianOpen(const int window)
{
   int maxN = (window>16?16:window);
   if(maxN<1) return g_med_buf_open[(g_med_open_idx>0)?(g_med_open_idx-1):0];
   int useN = (g_med_open_count<maxN? g_med_open_count : maxN);
   if(useN<=0) return 0.0;
   double tmp[16];
   int pos = g_med_open_idx;
   for(int i=0;i<useN;i++) { int j = pos - 1 - i; if(j<0) j += maxN; tmp[i] = g_med_buf_open[j]; }
   for(int i=1;i<useN;i++){ double key=tmp[i]; int k=i-1; while(k>=0 && tmp[k]>key){ tmp[k+1]=tmp[k]; k--; } tmp[k+1]=key; }
   int mid = useN/2; if((useN%2)==1) return tmp[mid]; else return 0.5*(tmp[mid-1]+tmp[mid]);
}

void PushMedianClose(const double v)
{
   int maxN = (input_prefilter_window>16?16:input_prefilter_window);
   if(maxN<3) maxN = 3;
   if((maxN % 2)==0) maxN++;
   if(g_med_close_count < maxN) g_med_close_count++;
   g_med_buf_close[g_med_close_idx] = v;
   g_med_close_idx++; if(g_med_close_idx>=maxN) g_med_close_idx=0;
}

double GetMedianClose(const int window)
{
   int maxN = (window>16?16:window);
   if(maxN<1) return g_med_buf_close[(g_med_close_idx>0)?(g_med_close_idx-1):0];
   int useN = (g_med_close_count<maxN? g_med_close_count : maxN);
   if(useN<=0) return 0.0;
   double tmp[16];
   int pos = g_med_close_idx;
   for(int i=0;i<useN;i++) { int j = pos - 1 - i; if(j<0) j += maxN; tmp[i] = g_med_buf_close[j]; }
   for(int i=1;i<useN;i++){ double key=tmp[i]; int k=i-1; while(k>=0 && tmp[k]>key){ tmp[k+1]=tmp[k]; k--; } tmp[k+1]=key; }
   int mid = useN/2; if((useN%2)==1) return tmp[mid]; else return 0.5*(tmp[mid-1]+tmp[mid]);
}

double SmoothedOpenDiff(const double realDiff)
{
   if(!input_avg_filter_enabled) return realDiff;
   double filtered = realDiff;
   if(input_use_prefilter_median && input_prefilter_window>=3 && (input_prefilter_window%2)==1)
   {
      PushMedianOpen(realDiff);
      filtered = GetMedianOpen(input_prefilter_window);
   }
   else
   {
      PushMedianOpen(realDiff);
      filtered = realDiff;
   }
   double alpha = 2.0 / (input_avg_period + 1.0);
   if(!g_ema_open_init){ g_ema_open = filtered; g_ema_open_init = true; }
   else { g_ema_open = g_ema_open + alpha * (filtered - g_ema_open); }
   return g_ema_open;
}

double SmoothedCloseDiff(const double realDiff)
{
   if(!input_avg_filter_enabled) return realDiff;
   double filtered = realDiff;
   if(input_use_prefilter_median && input_prefilter_window>=3 && (input_prefilter_window%2)==1)
   {
      PushMedianClose(realDiff);
      filtered = GetMedianClose(input_prefilter_window);
   }
   else
   {
      PushMedianClose(realDiff);
      filtered = realDiff;
   }
   double alpha = 2.0 / (input_avg_period + 1.0);
   if(!g_ema_close_init){ g_ema_close = filtered; g_ema_close_init = true; }
   else { g_ema_close = g_ema_close + alpha * (filtered - g_ema_close); }
   return g_ema_close;
}

// -----------------------------
// Zone Stability Filter Functions
// -----------------------------

// Check zone stability for a given diff value and threshold
bool CheckZoneStability(double current_diff, double threshold, bool &zone_stable_out, int &positive_count, int &negative_count)
{
   // Dynamic positive threshold: 50% of actual threshold for balanced filtering
   double positive_threshold = threshold * 0.5;
   
   if(current_diff >= positive_threshold)
   {
      positive_count++;
      negative_count = 0;
   }
   else if(current_diff <= input_zone_negative_threshold)
   {
      negative_count++;
      positive_count = 0;
   }
   // Neutral zone (between negative_threshold and positive_threshold): don't reset counters
   
   // Zone is stable when we have enough positive ticks and no recent negative ticks
   zone_stable_out = (positive_count >= input_zone_stability_ticks && negative_count == 0);
   
   return zone_stable_out;
}

// Reset zone stability state for open or close
void ResetZoneStability(bool is_open)
{
   if(is_open)
   {
      g_open_zone_stable = false;
      g_open_positive_count = 0;
      g_open_negative_count = 0;
   }
   else
   {
      g_close_zone_stable = false;
      g_close_positive_count = 0;
      g_close_negative_count = 0;
   }
}

int CountOpenPairs()
{
   int count = 0;
   for(int i=PositionsTotal()-1; i>=0; --i)
   {
      if(!PositionSelectByTicket(PositionGetTicket(i))) continue;
      if((string)PositionGetString(POSITION_SYMBOL) != g_symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != g_magic) continue;
      count++;
   }
   return count;
}

// ──────────────────────────────────────────────────────────────
// Drift Persistence Monitor (DPM)
// ──────────────────────────────────────────────────────────────

string DpmCsvFileName()
{
   return StringFormat("DPM_%d_%s.csv", (int)AccountInfoInteger(ACCOUNT_LOGIN), g_symbol);
}

string DpmResolveMasterSide()
{
   if(input_master_side == SIDE_BUY)  return "BUY";
   if(input_master_side == SIDE_SELL) return "SELL";
   if(g_auto_side_locked)
      return (g_effective_master_side == SIDE_BUY) ? "BUY" : "SELL";
   return "";
}

int DpmActiveSignalMode()
{
   if(input_time_gate_enabled)     return 3;
   if(input_avg_filter_enabled)    return 2;
   if(input_raw_stability_enabled) return 1;
   return 0;
}

int DpmPeerSpreadPts()
{
   return (g_point > 0.0) ? (int)MathRound(MathMax(0.0, (g_peer_ask - g_peer_bid)) / g_point) : 0;
}

void DpmRecordEvent(const bool isOpen, const int lvl, const int thPts,
                    const double snap, const double peak, const ulong durMs,
                    const int fired, const string side)
{
   DpmEvent ev;
   ev.isOpen       = isOpen;
   ev.level        = lvl + 1;
   ev.thresholdPts = thPts;
   ev.snapPts      = snap;
   ev.peakPts      = peak;
   ev.durationMs   = durMs;
   ev.fired        = fired;
   ev.signalMode   = DpmActiveSignalMode();
   ev.spreadMaster = SpreadPointsSelf();
   ev.spreadSlave  = DpmPeerSpreadPts();
   ev.avgSnap      = isOpen ? (g_ema_open_init ? g_ema_open : 0.0) : (g_ema_close_init ? g_ema_close : 0.0);
   ev.masterSide   = side;
   ev.eventTime    = TimeCurrent();

   g_dpm_ring[g_dpm_ring_head] = ev;
   g_dpm_ring_head = (g_dpm_ring_head + 1) % 50;
   if(g_dpm_ring_count < 50) g_dpm_ring_count++;

   if(isOpen)
   {
      g_dpm_open_evt_count[lvl]++;
      g_dpm_open_evt_last_ms[lvl] = durMs;
      if(g_dpm_open_evt_count[lvl] == 1 || durMs < g_dpm_open_evt_min_ms[lvl])
         g_dpm_open_evt_min_ms[lvl] = durMs;
      if(durMs > g_dpm_open_evt_max_ms[lvl])
         g_dpm_open_evt_max_ms[lvl] = durMs;
      g_dpm_open_evt_sum_ms[lvl] += (double)durMs;
   }
   else
   {
      g_dpm_close_evt_count[lvl]++;
      g_dpm_close_evt_last_ms[lvl] = durMs;
      if(g_dpm_close_evt_count[lvl] == 1 || durMs < g_dpm_close_evt_min_ms[lvl])
         g_dpm_close_evt_min_ms[lvl] = durMs;
      if(durMs > g_dpm_close_evt_max_ms[lvl])
         g_dpm_close_evt_max_ms[lvl] = durMs;
      g_dpm_close_evt_sum_ms[lvl] += (double)durMs;
   }

   if(input_dpm_csv_enabled)
   {
      string ts = StringFormat("%s.%03u",
                               TimeToString(ev.eventTime, TIME_DATE | TIME_MINUTES | TIME_SECONDS),
                               (uint)(durMs % 1000));
      string row = StringFormat("%s,%s,%s,%s,%d,%d,%.4f,%.4f,%u,%d,%d,%d,%d,%.4f\n",
                                ts, g_symbol,
                                isOpen ? "OPEN_ABOVE" : "CLOSE_ABOVE",
                                side,
                                ev.level, thPts,
                                snap, peak,
                                (uint)durMs,
                                fired,
                                ev.signalMode,
                                ev.spreadMaster, ev.spreadSlave,
                                ev.avgSnap);
      g_dpm_csv_buffer  += row;
      g_dpm_csv_pending  = true;
   }
}

void DpmObserveLevel(const double diff, const int thPts, const int lvl,
                     const bool isOpen, const ulong nw, const string side)
{
   bool   above   = isOpen ? g_dpm_open_above[lvl]    : g_dpm_close_above[lvl];
   ulong  startMs = isOpen ? g_dpm_open_start_ms[lvl] : g_dpm_close_start_ms[lvl];
   double peak    = isOpen ? g_dpm_open_peak[lvl]     : g_dpm_close_peak[lvl];
   double snap    = isOpen ? g_dpm_open_snap[lvl]     : g_dpm_close_snap[lvl];
   bool   fired   = isOpen ? g_dpm_open_fired[lvl]    : g_dpm_close_fired[lvl];

   if(diff >= (double)thPts)
   {
      if(!above)
      {
         above   = true;
         startMs = nw;
         snap    = diff;
         peak    = diff;
         fired   = false;
      }
      else if(diff > peak)
         peak = diff;
   }
   else
   {
      if(above)
      {
         if(StringLen(side) > 0)
         {
            const ulong dur = (nw > startMs) ? (nw - startMs) : 0;
            DpmRecordEvent(isOpen, lvl, thPts, snap, peak, dur, fired ? 1 : 0, side);
         }
         above = false;
         fired = false;
      }
   }

   if(isOpen)
   {
      g_dpm_open_above[lvl]    = above;
      g_dpm_open_start_ms[lvl] = startMs;
      g_dpm_open_peak[lvl]     = peak;
      g_dpm_open_snap[lvl]     = snap;
      g_dpm_open_fired[lvl]    = fired;
   }
   else
   {
      g_dpm_close_above[lvl]    = above;
      g_dpm_close_start_ms[lvl] = startMs;
      g_dpm_close_peak[lvl]     = peak;
      g_dpm_close_snap[lvl]     = snap;
      g_dpm_close_fired[lvl]    = fired;
   }
}

void DpmMasterTick(const ulong nw)
{
   const string side = DpmResolveMasterSide();
   const double diffO = DiffOpenPoints();
   const double diffC = DiffClosePoints();

   int openTh[3];
   openTh[0] = input_dpm_open_th1;
   openTh[1] = input_dpm_open_th2;
   openTh[2] = input_dpm_open_th3;

   int closeTh[3];
   closeTh[0] = input_dpm_close_th1;
   closeTh[1] = input_dpm_close_th2;
   closeTh[2] = input_dpm_close_th3;

   for(int i = 0; i < 3; i++)
   {
      if(input_dpm_track_open)
         DpmObserveLevel(diffO, openTh[i], i, true, nw, side);
      if(input_dpm_track_close)
         DpmObserveLevel(diffC, closeTh[i], i, false, nw, side);
   }
}

void DpmNotifyFired(const bool isOpen)
{
   if(!input_dpm_enabled) return;
   for(int i = 0; i < 3; i++)
   {
      if(isOpen  && g_dpm_open_above[i])  g_dpm_open_fired[i]  = true;
      if(!isOpen && g_dpm_close_above[i]) g_dpm_close_fired[i] = true;
   }
}

void DpmEnsureCsvHeader()
{
   if(g_dpm_csv_header_written) return;
   const string fname = DpmCsvFileName();
   int hCheck = FileOpen(fname, FILE_READ | FILE_SHARE_READ | FILE_ANSI);
   const bool isEmpty = (hCheck == INVALID_HANDLE || FileSize(hCheck) == 0);
   if(hCheck != INVALID_HANDLE) FileClose(hCheck);
   if(isEmpty)
   {
      int hw = FileOpen(fname, FILE_WRITE | FILE_SHARE_READ | FILE_ANSI);
      if(hw != INVALID_HANDLE)
      {
         FileWriteString(hw,
            "event_timestamp,symbol,action,master_side,threshold_level,threshold_pts,"
            "actual_diff_start_pts,peak_diff_pts,drift_duration_ms,fired_trade,"
            "signal_mode_active,master_spread_pts,slave_spread_pts,avg_diff_snap\n");
         FileClose(hw);
      }
   }
   g_dpm_csv_header_written = true;
}

void DpmFlushCsv()
{
   if(!g_dpm_csv_pending || StringLen(g_dpm_csv_buffer) == 0)
   {
      g_dpm_csv_pending = false;
      return;
   }
   DpmEnsureCsvHeader();
   const string fname = DpmCsvFileName();
   int h = FileOpen(fname, FILE_WRITE | FILE_READ | FILE_SHARE_READ | FILE_ANSI);
   if(h == INVALID_HANDLE)
   {
      g_dpm_csv_pending = false;
      g_dpm_csv_buffer  = "";
      return;
   }
   FileSeek(h, 0, SEEK_END);
   FileWriteString(h, g_dpm_csv_buffer);
   FileClose(h);
   g_dpm_csv_buffer  = "";
   g_dpm_csv_pending = false;
}

string DpmHudStatsLine(const bool isOpen, const int lvl)
{
   const int    cnt  = isOpen ? g_dpm_open_evt_count[lvl]   : g_dpm_close_evt_count[lvl];
   const ulong  last = isOpen ? g_dpm_open_evt_last_ms[lvl] : g_dpm_close_evt_last_ms[lvl];
   const ulong  mn   = isOpen ? g_dpm_open_evt_min_ms[lvl]  : g_dpm_close_evt_min_ms[lvl];
   const ulong  mx   = isOpen ? g_dpm_open_evt_max_ms[lvl]  : g_dpm_close_evt_max_ms[lvl];
   const double sum  = isOpen ? g_dpm_open_evt_sum_ms[lvl]  : g_dpm_close_evt_sum_ms[lvl];
   const int    th   = isOpen ? (lvl == 0 ? input_dpm_open_th1  : (lvl == 1 ? input_dpm_open_th2  : input_dpm_open_th3))
                               : (lvl == 0 ? input_dpm_close_th1 : (lvl == 1 ? input_dpm_close_th2 : input_dpm_close_th3));
   const ulong  avg  = (cnt > 0) ? (ulong)(sum / (double)cnt) : 0;
   return StringFormat(" lv%d(%dpt): last=%ums avg=%ums min=%ums max=%ums n=%d",
                       lvl + 1, th, (uint)last, (uint)avg, (uint)mn, (uint)mx, cnt);
}

void DpmDisplayBlock(int &line)
{
   if(!input_dpm_enabled || input_role != ROLE_MASTER) return;
   DisplaySetLine(line++, "[ DPM ]");
   if(input_dpm_track_open)
   {
      DisplaySetLine(line++, " Open:");
      for(int i = 0; i < 3; i++) DisplaySetLine(line++, DpmHudStatsLine(true, i));
   }
   if(input_dpm_track_close)
   {
      DisplaySetLine(line++, " Close:");
      for(int i = 0; i < 3; i++) DisplaySetLine(line++, DpmHudStatsLine(false, i));
   }
   if(input_dpm_hud_rows > 0 && g_dpm_ring_count > 0)
   {
      DisplaySetLine(line++, " Recent events:");
      int show = MathMin(input_dpm_hud_rows, g_dpm_ring_count);
      for(int r = 0; r < show; r++)
      {
         int idx = g_dpm_ring_head - 1 - r;
         if(idx < 0) idx += 50;
         DpmEvent ev = g_dpm_ring[idx];
         DisplaySetLine(line++, StringFormat("  %s | %s lv%d | %s | %.1fpt peak=%.1fpt | %dms | f=%d",
            TimeToString(ev.eventTime, TIME_MINUTES | TIME_SECONDS),
            ev.isOpen ? "OPEN " : "CLOSE",
            ev.level, ev.masterSide,
            ev.snapPts, ev.peakPts,
            (int)ev.durationMs, ev.fired));
      }
   }
}

void MaybeOpenPair()
{
   if(g_role_conflict) return;
   if(!(input_role==ROLE_MASTER)) return;
   // Account authorization check
   if(!IsTradeAuthorized()) return;
   // Check lot limit
   if(IsAuthAPIEnabled() && g_account_max_lots > 0 && input_lot > g_account_max_lots)
   {
      Print(INTERNAL_BROKER_ERROR);
      LogEvent("BROKER_COMMAND", INTERNAL_BROKER_ERROR);
      return;
   }
   // Update scheduled close only mode state
   UpdateScheduledCloseOnlyMode();
   // Close Only mode: prevent new orders
   if(g_close_only_mode || NewsCalIsBlocking()) return;
   // Saturday quiet window: block opens
   if(IsInSaturdayQuietWindow()) return;
   if(!g_stable_peer_alive) return; // do not operate without peer
   if((int)(TimeCurrent() - g_last_open_time) < GetEffectiveOpenCooldownSeconds()) return;
   if(CountOpenPairs() >= input_max_open_pairs) return;
   if(!ReadPeerQuotes()) return;
   if(!QuotesFresh()) return;
   if(!SelfSpreadOk()) return;
   if(!PeerSpreadOk()) return;

   // Min balance checks on both peers (fail-safe: require fresh peer info)
   if(input_min_balance_master_usd > 0.0 || input_min_balance_slave_usd > 0.0)
   {
      double m_bal = AccountInfoDouble(ACCOUNT_BALANCE); double s_bal=0.0; ulong s_ts=0;
      bool s_ok = ReadPeerBalanceFresh(s_bal, s_ts);
      
      // Check master balance requirement
      if(input_min_balance_master_usd > 0.0 && m_bal < input_min_balance_master_usd) return;
      
      // Check slave balance requirement
      if(input_min_balance_slave_usd > 0.0)
      {
         if(!s_ok || s_bal < input_min_balance_slave_usd) return;
      }
   }

   // === SIDE_AUTO: evaluate both sides when no orders and not yet locked ===
   if(input_master_side == SIDE_AUTO && !g_auto_side_locked)
   {
      double diffBuy  = DiffOpenPointsFor(true);
      double diffSell = DiffOpenPointsFor(false);
      int threshold   = GetOpenThresholdPoints();

      bool buyReady  = (diffBuy  >= threshold);
      bool sellReady = (diffSell >= threshold);

      if(!buyReady && !sellReady) return;

      if(buyReady && sellReady)
         g_effective_master_side = (diffBuy >= diffSell) ? SIDE_BUY : SIDE_SELL;
      else if(buyReady)
         g_effective_master_side = SIDE_BUY;
      else
         g_effective_master_side = SIDE_SELL;

      g_auto_side_locked = true;
      ResetSmoothingBuffersOpen();
      WriteMasterConfig();
      LogEvent("AUTO_SIDE_LOCKED", StringFormat("side=%s;diffBuy=%.1f;diffSell=%.1f;threshold=%d",
               (g_effective_master_side==SIDE_BUY?"BUY":"SELL"), diffBuy, diffSell, threshold));
   }

   // Safety: SIDE_AUTO must resolve to BUY or SELL before opening
   if(input_master_side == SIDE_AUTO)
   {
      if(!g_auto_side_locked || (g_effective_master_side != SIDE_BUY && g_effective_master_side != SIDE_SELL))
      {
         LogEvent("AUTO_SAFETY_BLOCK", "effective_side_not_resolved");
         return;
      }
   }

   // Pre-send recheck: compute diff now
   double diffOpen = DiffOpenPoints();
   bool triggerOpen = false;
   
   // === ZONE STABILITY CHECK (applies to all modes) ===
   if(input_zone_stability_enabled)
   {
      if(!CheckZoneStability(diffOpen, GetOpenThresholdPoints(), g_open_zone_stable, g_open_positive_count, g_open_negative_count))
      {
         // Zone not stable - reset all pending states
         g_open_pending = false;
         g_open_ok_count = 0;
         g_raw_open_pending = false;
         g_raw_open_stable_count = 0;
         return;
      }
   }
   
   // PRIORITY: Time-Gate > Averaging > Raw Stability > Simple
   if(input_time_gate_enabled)
   {
      double enterTh = (double)GetOpenThresholdPoints();
      double resetTh = (double)(GetOpenThresholdPoints() - input_time_gate_hysteresis_offset);
      if(diffOpen >= enterTh)
      {
         if(!g_tg_open_above)
         {
            g_tg_open_above    = true;
            g_tg_open_start_ms = NowMs();
            g_tg_open_fired    = false;
            LogEvent("TG_OPEN_START", StringFormat("diff=%.1f;th=%d", diffOpen, GetOpenThresholdPoints()));
         }
         ulong held = NowMs() - g_tg_open_start_ms;
         if(input_time_gate_timeout_ms > 0 && held > (ulong)input_time_gate_timeout_ms)
         {
            g_tg_open_above = false;
            LogEvent("TG_OPEN_TIMEOUT", StringFormat("held=%I64u;th=%d", held, GetOpenThresholdPoints()));
            return;
         }
         if(held >= (ulong)input_time_gate_open_ms)
         {
            triggerOpen     = true;
            g_tg_open_above = false;
            g_tg_open_fired = true;
            if(input_zone_stability_enabled) ResetZoneStability(true);
            LogEvent("TG_OPEN_CONFIRMED", StringFormat("diff=%.1f;held=%I64u;th=%d", diffOpen, held, GetOpenThresholdPoints()));
         }
         else
         {
            return;
         }
      }
      else if(diffOpen < resetTh)
      {
         if(g_tg_open_above)
         {
            g_tg_open_above = false;
            LogEvent("TG_OPEN_RESET", StringFormat("diff=%.1f;below_reset=%.1f", diffOpen, resetTh));
         }
         return;
      }
      else
      {
         return;
      }
   }
   else if(input_avg_filter_enabled)
   {
      // Averaging logic (highest priority)
      if(input_avg_signal_cooldown_ms > 0 && (NowMs() - g_last_avg_open_signal_ms) < (ulong)input_avg_signal_cooldown_ms) return;
      double avgOpen = SmoothedOpenDiff(diffOpen);
      double thrEff = (double)(GetOpenThresholdPoints() + input_diff_hysteresis_points);
      if(!g_open_pending)
      {
         // Zone stability check for averaging mode
         if(avgOpen >= thrEff && (!input_zone_stability_enabled || g_open_zone_stable))
         {
            g_open_pending = true; g_open_snapshot_avg = avgOpen; g_open_ok_count = 0; g_open_deadline_ms = NowMs() + (ulong)input_confirm_timeout_ms;
         }
         return;
      }
      else
      {
         // Zone stability check during confirmation
         if(input_zone_stability_enabled && !g_open_zone_stable)
         {
            g_open_pending = false;
            g_open_ok_count = 0;
            LogEvent("OPEN_AVG_ZONE_RESET", StringFormat("diff=%.1f;avg=%.1f;zone_unstable", diffOpen, avgOpen));
            return;
         }
         
         bool ok = true;
         if(input_real_confirm_enabled)
         {
            double need = MathMax(g_open_snapshot_avg, thrEff) + (double)input_epsilon_diff_points;
            ok = (diffOpen >= need);
         }
         else
         {
            ok = (avgOpen >= thrEff);
         }
         if(ok) g_open_ok_count++; else g_open_ok_count = 0;
         if(g_open_ok_count >= input_confirm_ticks)
         {
            triggerOpen = true; g_open_pending = false; g_last_avg_open_signal_ms = NowMs();
            // Reset zone stability counters after trigger
            if(input_zone_stability_enabled) ResetZoneStability(true);
         }
         else
         {
            if(input_confirm_timeout_ms>0 && NowMs() > g_open_deadline_ms) { g_open_pending = false; g_open_ok_count = 0; }
            if(!triggerOpen) return;
         }
      }
   }
   else if(input_raw_stability_enabled)
   {
      // Raw stability logic (second priority)
      double enterThreshold = (double)GetOpenThresholdPoints();
      double resetThreshold = (double)(GetOpenThresholdPoints() - input_raw_hysteresis_offset);
      
      if(!g_raw_open_pending)
      {
         // Zone stability check for raw stability mode
         if(diffOpen >= enterThreshold && (!input_zone_stability_enabled || g_open_zone_stable))
         {
            g_raw_open_pending = true;
            g_raw_open_stable_count = 1;
            g_raw_open_start_ms = NowMs();
            LogEvent("RAW_OPEN_START", StringFormat("diff=%.1f;count=1;reset_at=%.1f;zone_stable=%s", 
                     diffOpen, resetThreshold, g_open_zone_stable?"true":"false"));
         }
         return;
      }
      else
      {
         // Zone stability check during raw stability confirmation
         if(input_zone_stability_enabled && !g_open_zone_stable)
         {
            g_raw_open_pending = false;
            g_raw_open_stable_count = 0;
            LogEvent("RAW_OPEN_ZONE_RESET", StringFormat("diff=%.1f;zone_unstable", diffOpen));
            return;
         }
         
         if(diffOpen < resetThreshold)
         {
            g_raw_open_pending = false;
            g_raw_open_stable_count = 0;
            LogEvent("RAW_OPEN_RESET", StringFormat("diff=%.1f;below_reset=%.1f", 
                     diffOpen, resetThreshold));
            return;
         }
         
         g_raw_open_stable_count++;
         LogEvent("RAW_OPEN_TICK", StringFormat("diff=%.1f;count=%d/%d", 
                  diffOpen, g_raw_open_stable_count, input_raw_stability_ticks));
         
         if(g_raw_open_stable_count >= input_raw_stability_ticks)
         {
            triggerOpen = true;
            g_raw_open_pending = false;
            LogEvent("RAW_OPEN_CONFIRMED", StringFormat("diff=%.1f;final_count=%d", 
                     diffOpen, g_raw_open_stable_count));
            // Reset zone stability counters after trigger
            if(input_zone_stability_enabled) ResetZoneStability(true);
         }
         
         if((NowMs() - g_raw_open_start_ms) > (ulong)input_raw_stability_timeout_ms)
         {
            g_raw_open_pending = false;
            g_raw_open_stable_count = 0;
            LogEvent("RAW_OPEN_TIMEOUT", StringFormat("elapsed_ms=%I64u", 
                     NowMs() - g_raw_open_start_ms));
         }
         
         if(!triggerOpen) return;
      }
   }
   else
   {
      // Simple instant logic (lowest priority) with zone stability check
      if(diffOpen < GetOpenThresholdPoints()) return;
      // Zone stability check for simple mode
      if(input_zone_stability_enabled && !g_open_zone_stable) return;
      triggerOpen = true;
      // Reset zone stability counters after trigger
      if(input_zone_stability_enabled) ResetZoneStability(true);
   }


   if(!triggerOpen) return;
   DpmNotifyFired(true);

   string cmd_id = NewCmdId(); g_last_cmd_id = cmd_id;
   
   // Log the trigger source for automatic opens
   string triggerSource = "UNKNOWN";
   if(input_time_gate_enabled) triggerSource = "AUTO_TIME_GATE";
   else if(input_avg_filter_enabled) triggerSource = "AUTO_AVERAGING";
   else if(input_raw_stability_enabled) triggerSource = "AUTO_RAW_STABILITY";
   else triggerSource = "AUTO_SIMPLE";
   LogEvent("OPEN_TRIGGER", StringFormat("source=%s;cmd_id=%s;diffOpen=%.1f", triggerSource, cmd_id, DiffOpenPoints()));

   // Dry run path: pretend master open succeeded then write open_cmd
   if(DryEnabled())
   {
      g_last_open_time = TimeCurrent();
      ulong created_ms = NowMs(); 
      // CRITICAL FIX: Ensure expire_ms is always positive and reasonable
      int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0)? DryOverrideExpireMs(): input_cmd_expire_ms;
      if(expire_ms <= 0) expire_ms = 60000; // Default 60 seconds if invalid (increased for timezone safety)
      string lineDR = StringFormat("1,%s,%I64d,%s,%s,%s,%.2f,%.2f,%d,%I64u,%d,%d,%d,%.5f,%.5f,%.5f,%.5f,%.1f\n",
         cmd_id,(long)g_seq,cmd_id,g_symbol,((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"),input_lot_master,input_lot_slave,input_slippage_points,created_ms,expire_ms,input_open_threshold_points,input_close_threshold_points,
         g_self_bid,g_self_ask,g_peer_bid,g_peer_ask,diffOpen);
      FileWriteAllAtomic(PathOpenCmd(), lineDR);
      LogEvent("OPEN_CMD", StringFormat("cmd_id=%s;side=%s;lotM=%.2f;lotS=%.2f;expire_ms=%d;dOpen=%.1f;mb=%.5f;ma=%.5f;sb=%.5f;sa=%.5f", cmd_id, ((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"), input_lot_master, input_lot_slave, expire_ms, diffOpen, g_self_bid, g_self_ask, g_peer_bid, g_peer_ask));
      g_pending_open_edge_points = DiffOpenPoints(); g_waiting_slave_open_ack=true; g_pending_open_cmd_id=cmd_id; g_pending_open_created_ms=created_ms; g_rollback_initiated=false;
      g_early_warning_sent = false; // reset warning flag
      string ackSelf = StringFormat("1,%s,%I64d,%s,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", "0.0", 1, 0);
      FileWriteAllAtomic(PathOpenAckSelf(), ackSelf);
      LogEvent("OPEN_ACK_MASTER", StringFormat("cmd_id=%s;ok=1;price=0.0;err=0", cmd_id));
      // ENHANCED: Set extended grace period to prevent immediate close (consistent with MT4)
      g_last_peer_open_ack_ms = 0;
      g_open_grace_until_ms = NowMs() + (ulong)MathMax(input_ack_timeout_ms + 2000, input_close_cooldown_seconds * 1000);
      return;
   }

   // Real trading: send master order first
   ulong tkt=0; double price=0.0; bool ok = PlaceOrder((g_effective_master_side==SIDE_BUY), input_lot_master, tkt, price);
   string ackSelf2 = StringFormat("1,%s,%I64d,%s,%.5f,%d,%d\n", cmd_id, (long)g_seq, "N/A", price, ok?1:0, ok?0:(int)GetLastError());
   FileWriteAllAtomic(PathOpenAckSelf(), ackSelf2);
   LogEvent("OPEN_ACK_MASTER", StringFormat("cmd_id=%s;ok=%d;price=%.5f;err=%d", cmd_id, ok?1:0, price, ok?0:(int)GetLastError()));
   if(!ok){ g_last_open_time = TimeCurrent(); return; }

   g_last_open_time = TimeCurrent();
   PairMapSelfUpsert(cmd_id, tkt); CacheUpsert(cmd_id, tkt); WritePositions(); CompactPairMapSelf();

   // Write open_cmd with audit
   ulong created_ms2 = NowMs(); 
   // CRITICAL FIX: Ensure expire_ms is always positive and reasonable
   int expire_ms2 = (DryEnabled() && DryOverrideExpireMs()>0)? DryOverrideExpireMs(): input_cmd_expire_ms;
   if(expire_ms2 <= 0) expire_ms2 = 60000; // Default 60 seconds if invalid (increased for timezone safety)
   string line = StringFormat("1,%s,%I64d,%s,%s,%s,%.2f,%.2f,%d,%I64u,%d,%d,%d,%.5f,%.5f,%.5f,%.5f,%.1f\n",
      cmd_id,(long)g_seq,cmd_id,g_symbol,((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"),input_lot_master,input_lot_slave,input_slippage_points,created_ms2,expire_ms2,input_open_threshold_points,input_close_threshold_points,
      g_self_bid,g_self_ask,g_peer_bid,g_peer_ask,diffOpen);
   FileWriteAllAtomic(PathOpenCmd(), line);
   LogEvent("OPEN_CMD", StringFormat("cmd_id=%s;side=%s;lotM=%.2f;lotS=%.2f;expire_ms=%d;dOpen=%.1f;mb=%.5f;ma=%.5f;sb=%.5f;sa=%.5f", cmd_id, ((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"), input_lot_master, input_lot_slave, expire_ms2, diffOpen, g_self_bid, g_self_ask, g_peer_bid, g_peer_ask));
   g_pending_open_edge_points = DiffOpenPoints(); g_waiting_slave_open_ack=true; g_pending_open_cmd_id=cmd_id; g_pending_open_created_ms=created_ms2; g_rollback_initiated=false;
   g_early_warning_sent = false; // reset warning flag
   // ENHANCED: Set extended grace period to prevent immediate close (consistent with MT4)
   g_last_peer_open_ack_ms = 0;
   g_open_grace_until_ms = NowMs() + (ulong)MathMax(input_ack_timeout_ms + 2000, input_close_cooldown_seconds * 1000);
}

void MaybeClosePair()
{
   if(g_role_conflict) return;
   if(!(input_role==ROLE_MASTER)) return;
   // Account authorization check
   if(!IsTradeAuthorized()) return;
   
   // Evaluate both L1 and L2 block states
   bool l1_blocked = IsDiffCloseBlocked();
   bool l2_blocked = IsDiffCloseBlockedL2();
   
   // If both levels are blocked, reset confirmation state and return
   if (l1_blocked && l2_blocked)
   {
      g_close_pending = false;
      g_close_ok_count = 0;
      g_raw_close_pending = false;
      g_raw_close_stable_count = 0;
      
      if (input_verbose_journal_logs)
      {
         string reason = "";
         if (g_diff_close_blocked_by_tp) reason += "[L1-TP not met] ";
         if (g_diff_close_blocked_by_sl) reason += "[L1-SL not met] ";
         if (g_diff_close_blocked_by_tp_l2) reason += "[L2-TP not met] ";
         if (g_diff_close_blocked_by_sl_l2) reason += "[L2-SL not met] ";
         
         if (reason != "")
         {
            static datetime last_log_time = 0;
            if (TimeCurrent() - last_log_time > 60)
            {
               Print("[DIFF-CLOSE] Blocked: ", reason);
               last_log_time = TimeCurrent();
            }
         }
      }
      return;
   }
   
   // If L1 is blocked, reset its confirmation state to prevent accumulation
   if (l1_blocked)
   {
      g_close_pending = false;
      g_close_ok_count = 0;
      g_raw_close_pending = false;
      g_raw_close_stable_count = 0;
   }
   
   // Saturday quiet window: block any closes
   if(IsInSaturdayQuietWindow()) return;
   
   // CRITICAL: Enhanced protection against immediate close after open
   // Do not auto-close while waiting for slave to acknowledge an open
   if(g_waiting_slave_open_ack) return;
   
   // Extended grace period after open command sent (with buffer)
   if(g_pending_open_created_ms > 0 && (NowMs() - g_pending_open_created_ms) < (ulong)(input_ack_timeout_ms + 2000)) return;
   
   // Grace period after peer ACK received
   if(g_last_peer_open_ack_ms>0 && (NowMs()-g_last_peer_open_ack_ms) < (ulong)input_ack_timeout_ms) return;
   
   // Consolidated grace window across bursts of opens
   if(NowMs() < g_open_grace_until_ms) return;
   
   // Close only if we actually have open trades to avoid immediate close-after-open effect
   if(CountOpenPairs()<=0) return;
   
   // Close cooldown: avoid normal auto-close until elapsed; do not block reconcile paths elsewhere
   if(g_last_pair_both_open_time>0)
   {
      if((int)(TimeCurrent() - g_last_pair_both_open_time) < GetEffectiveCloseCooldownSeconds())
         return;
   }
   if(!ReadPeerQuotes()) return;
   if(!QuotesFresh()) return;
   
   // เพิ่มการเช็ค peer data reliability ก่อนใช้ข้อมูล
   bool peer_data_reliable = true;
   
   if(!g_stable_peer_alive)
   {
      ulong now = NowMs();
      ulong quote_age = (now >= g_peer_quote_ms) ? (now - g_peer_quote_ms) : 999999;
      ulong heartbeat_age = (g_peer_hb_ms > 0 && now >= g_peer_hb_ms) ? (now - g_peer_hb_ms) : 999999;
      
      string unreliable_reason = "";
      if(quote_age > 5000)
      {
         peer_data_reliable = false;
         unreliable_reason = "quote_stale";
      }
      else if(heartbeat_age > 30000)
      {
         peer_data_reliable = false;
         unreliable_reason = "heartbeat_stale";
      }
      
      if(!peer_data_reliable)
      {
         g_close_blocked_count++;
         
         if(g_last_peer_data_reliable)
         {
            LogEvent("CLOSE_BLOCKED_START", 
                     StringFormat("peer_data_unreliable;reason=%s;quote_age=%I64u;hb_age=%I64u;peer_alive=%s", 
                     unreliable_reason, quote_age, heartbeat_age, (g_peer_alive ? "true" : "false")));
            g_last_close_blocked_log_ms = now;
         }
         else if((now - g_last_close_blocked_log_ms) >= 60000)
         {
            LogEvent("CLOSE_BLOCKED_SUMMARY", 
                     StringFormat("still_unreliable;reason=%s;count=%d;duration_s=%I64u;last_quote_age=%I64u;last_hb_age=%I64u;consec_fails=%d", 
                     unreliable_reason, g_close_blocked_count, (now - g_last_close_blocked_log_ms)/1000, 
                     quote_age, heartbeat_age, g_heartbeat_consecutive_fails));
            g_last_close_blocked_log_ms = now;
            g_close_blocked_count = 0;
         }
         g_last_peer_data_reliable = false;
      }
      else
      {
         if(!g_last_peer_data_reliable)
         {
            LogEvent("CLOSE_UNBLOCKED", 
                     StringFormat("peer_data_reliable_restored;blocked_count=%d;total_duration_s=%I64u;quote_age=%I64u;hb_age=%I64u", 
                     g_close_blocked_count, (now - g_last_close_blocked_log_ms)/1000,
                     quote_age, heartbeat_age));
            g_close_blocked_count = 0;
         }
         g_last_peer_data_reliable = true;
      }
   }
   
   if(!peer_data_reliable) return;
   
   double diffClose = DiffClosePoints();
   bool triggerClose = false;
   string triggerSource = "UNKNOWN";

   // Loss rounds ignore the profit close. A raised schedule threshold still blocks.
   if(CloseThresholdBase() <= input_close_threshold_points && g_close_round_latched && g_close_round_is_loss)
   {
      double edge = g_close_round_open_edge;
      if(edge < 0.0) edge = 0.0;
      double loss_points = edge * (double)g_close_loss_percent_of_edge / 100.0;
      if((edge + diffClose) > -loss_points)
         return;
      triggerClose = true;
      triggerSource = "AUTO_LOSS_ROUND";
      LogEvent("LOSS_ROUND_CLOSE", StringFormat("edge=%.1f;diffClose=%.1f;loss_points=%.1f;percent=%d",
         edge, diffClose, loss_points, g_close_loss_percent_of_edge));
   }
   
   // === LEVEL-2: Instant close path (no averaging/stability/zone check) ===
   if (!triggerClose && !l2_blocked && diffClose >= GetCloseThresholdPoints())
   {
      triggerClose = true;
      triggerSource = "AUTO_L2_INSTANT";
      LogEvent("L2_CLOSE_TRIGGERED", StringFormat("diffClose=%.1f;threshold=%d;pnl=%.1f", 
               diffClose, GetCloseThresholdPoints(), CalculateMasterOrderPnLPoints()));
      g_close_pending = false;
      g_close_ok_count = 0;
      g_raw_close_pending = false;
      g_raw_close_stable_count = 0;
   }
   
   // === LEVEL-1: Normal flow with averaging/stability (only if L2 didn't trigger) ===
   if (!triggerClose && !l1_blocked)
   {
      if(input_zone_stability_enabled)
      {
         if(!g_close_zone_stable)
         {
            g_close_pending = false;
            g_close_ok_count = 0;
            g_raw_close_pending = false;
            g_raw_close_stable_count = 0;
            return;
         }
      }
      
      if(input_time_gate_enabled)
      {
         double enterTh = (double)GetCloseThresholdPoints();
         double resetTh = (double)(GetCloseThresholdPoints() - input_time_gate_hysteresis_offset);
         if(diffClose >= enterTh)
         {
            if(!g_tg_close_above)
            {
               g_tg_close_above    = true;
               g_tg_close_start_ms = NowMs();
               g_tg_close_fired    = false;
               LogEvent("TG_CLOSE_START", StringFormat("diff=%.1f;th=%d", diffClose, GetCloseThresholdPoints()));
            }
            ulong held = NowMs() - g_tg_close_start_ms;
            if(input_time_gate_timeout_ms > 0 && held > (ulong)input_time_gate_timeout_ms)
            {
               g_tg_close_above = false;
               LogEvent("TG_CLOSE_TIMEOUT", StringFormat("held=%I64u;th=%d", held, GetCloseThresholdPoints()));
               return;
            }
            if(held >= (ulong)input_time_gate_close_ms)
            {
               triggerClose      = true;
               triggerSource     = "AUTO_L1_TIME_GATE";
               g_tg_close_above  = false;
               g_tg_close_fired  = true;
               if(input_zone_stability_enabled) ResetZoneStability(false);
               LogEvent("TG_CLOSE_CONFIRMED", StringFormat("diff=%.1f;held=%I64u;th=%d", diffClose, held, GetCloseThresholdPoints()));
            }
            else
            {
               return;
            }
         }
         else if(diffClose < resetTh)
         {
            if(g_tg_close_above)
            {
               g_tg_close_above = false;
               LogEvent("TG_CLOSE_RESET", StringFormat("diff=%.1f;below_reset=%.1f", diffClose, resetTh));
            }
            return;
         }
         else
         {
            return;
         }
      }
      else if(input_avg_filter_enabled)
      {
         if(input_avg_signal_cooldown_ms > 0 && (NowMs() - g_last_avg_close_signal_ms) < (ulong)input_avg_signal_cooldown_ms) return;
         double avgClose = SmoothedCloseDiff(diffClose);
         double thrEff = (double)(GetCloseThresholdPoints() + input_diff_hysteresis_points);
         if(!g_close_pending)
         {
            if(avgClose >= thrEff && (!input_zone_stability_enabled || g_close_zone_stable))
            {
               g_close_pending = true; g_close_snapshot_avg = avgClose; g_close_ok_count = 0; g_close_deadline_ms = NowMs() + (ulong)input_confirm_timeout_ms;
            }
            return;
         }
         else
         {
            if(input_zone_stability_enabled && !g_close_zone_stable)
            {
               g_close_pending = false;
               g_close_ok_count = 0;
               LogEvent("CLOSE_AVG_ZONE_RESET", StringFormat("diff=%.1f;avg=%.1f;zone_unstable", diffClose, avgClose));
               return;
            }
            
            bool ok = true;
            if(input_real_confirm_enabled)
            {
               double need = MathMax(g_close_snapshot_avg, thrEff) + (double)input_epsilon_diff_points;
               ok = (diffClose >= need);
            }
            else
            {
               ok = (avgClose >= thrEff);
            }
            if(ok) g_close_ok_count++; else g_close_ok_count = 0;
            if(g_close_ok_count >= input_confirm_ticks)
            {
               LogEvent("AVG_CLOSE_CONFIRMED", StringFormat("avgClose=%.1f;realClose=%.1f;thrEff=%.1f;count=%d/%d", 
                        avgClose, diffClose, thrEff, g_close_ok_count, input_confirm_ticks));
               triggerClose = true; g_close_pending = false; g_last_avg_close_signal_ms = NowMs();
               triggerSource = "AUTO_L1_AVERAGING";
               if(input_zone_stability_enabled) ResetZoneStability(false);
            }
            else
            {
               if(input_confirm_timeout_ms>0 && NowMs() > g_close_deadline_ms) { g_close_pending = false; g_close_ok_count = 0; }
               if(!triggerClose) return;
            }
         }
      }
      else if(input_raw_stability_enabled)
      {
         double enterThreshold = (double)GetCloseThresholdPoints();
         double resetThreshold = (double)(GetCloseThresholdPoints() - input_raw_hysteresis_offset);
         
         if(!g_raw_close_pending)
         {
            if(diffClose >= enterThreshold && (!input_zone_stability_enabled || g_close_zone_stable))
            {
               g_raw_close_pending = true;
               g_raw_close_stable_count = 1;
               g_raw_close_start_ms = NowMs();
               LogEvent("RAW_CLOSE_START", StringFormat("diff=%.1f;count=1;reset_at=%.1f;zone_stable=%s", 
                        diffClose, resetThreshold, g_close_zone_stable?"true":"false"));
            }
            return;
         }
         else
         {
            if(input_zone_stability_enabled && !g_close_zone_stable)
            {
               g_raw_close_pending = false;
               g_raw_close_stable_count = 0;
               LogEvent("RAW_CLOSE_ZONE_RESET", StringFormat("diff=%.1f;zone_unstable", diffClose));
               return;
            }
            
            if(diffClose < resetThreshold)
            {
               g_raw_close_pending = false;
               g_raw_close_stable_count = 0;
               LogEvent("RAW_CLOSE_RESET", StringFormat("diff=%.1f;below_reset=%.1f", 
                        diffClose, resetThreshold));
               return;
            }
            
            g_raw_close_stable_count++;
            LogEvent("RAW_CLOSE_TICK", StringFormat("diff=%.1f;count=%d/%d", 
                     diffClose, g_raw_close_stable_count, input_raw_stability_ticks));
            
            if(g_raw_close_stable_count >= input_raw_stability_ticks)
            {
               triggerClose = true;
               g_raw_close_pending = false;
               triggerSource = "AUTO_L1_RAW_STABILITY";
               LogEvent("RAW_CLOSE_CONFIRMED", StringFormat("diff=%.1f;final_count=%d", 
                        diffClose, g_raw_close_stable_count));
               if(input_zone_stability_enabled) ResetZoneStability(false);
            }
            
            if((NowMs() - g_raw_close_start_ms) > (ulong)input_raw_stability_timeout_ms)
            {
               g_raw_close_pending = false;
               g_raw_close_stable_count = 0;
               LogEvent("RAW_CLOSE_TIMEOUT", StringFormat("elapsed_ms=%I64u", 
                        NowMs() - g_raw_close_start_ms));
            }
            
            if(!triggerClose) return;
         }
      }
      else
      {
         if(diffClose < GetCloseThresholdPoints()) return;
         if(input_zone_stability_enabled && !g_close_zone_stable) return;
         triggerClose = true;
         triggerSource = "AUTO_L1_SIMPLE";
         if(input_zone_stability_enabled) ResetZoneStability(false);
      }
   }

   if(!triggerClose) return;
   DpmNotifyFired(false);

   // ENHANCED: Add detailed logging for close trigger analysis
   double currentAvgClose = input_avg_filter_enabled ? SmoothedCloseDiff(diffClose) : diffClose;
   LogEvent("CLOSE_TRIGGER_DETAIL", StringFormat("mode=%s;diffClose=%.1f;avgClose=%.1f;threshold=%d;pending=%s;zone_stable=%s", 
            triggerSource, diffClose, currentAvgClose, GetCloseThresholdPoints(), 
            g_close_pending?"true":"false", g_close_zone_stable?"true":"false"));
   LogEvent("CLOSE_TRIGGER", StringFormat("source=%s;diffClose=%.1f", triggerSource, DiffClosePoints()));
   
   string cmd_id = NewCmdId(); ulong created_ms = NowMs();
   // CRITICAL FIX: Ensure expire_ms is always positive and reasonable
   int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0) ? DryOverrideExpireMs() : input_cmd_expire_ms;
   if(expire_ms <= 0) expire_ms = 60000; // Default 60 seconds if invalid (increased for timezone safety)
   if(DryEnabled())
   {
      if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
      {
         // Dry-run: emit close_cmd and ack immediately
         string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
         FileWriteAllAtomic(PathCloseCmd(), line);
         LogEvent("CLOSE_CMD", StringFormat("cmd_id=%s;reason=AUTO;diffClose=%.1f;threshold=%d;action=CLOSE", cmd_id, diffClose, GetCloseThresholdPoints()));
         int latency = DryDelayMs(); if(latency>0) Sleep(latency);
         string ackSelf = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0);
         FileWriteAll(PathCloseAckSelf(), ackSelf);
      }
      return;
   }

   // Real close all by magic (simplified). Emit cmd to slave only after local success
   bool ok = CloseAllByMagic();
   string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError());
   FileWriteAll(PathCloseAckSelf(), ack);
   LogEvent("CLOSE_ACK_MASTER", StringFormat("cmd_id=%s;ok=%d;err=%d", cmd_id, ok?1:0, ok?0:(int)GetLastError()));
   if(ok)
   {
      string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
      FileWriteAllAtomic(PathCloseCmd(), line);
      LogEvent("CLOSE_CMD", StringFormat("cmd_id=%s;reason=AUTO;diffClose=%.1f;threshold=%d;action=CLOSE", cmd_id, diffClose, GetCloseThresholdPoints()));
   }
   else
   {
      LogEvent("CLOSE_LOCAL_FAIL", StringFormat("reason=AUTO;err=%d", (int)GetLastError()));
   }
}

void SlaveProcessOpenCmd()
{
   if(g_role_conflict) return;
   if(input_role==ROLE_MASTER) return;
   // Account authorization check
   if(!IsTradeAuthorized()) return;
   string s; if(!FileReadAll(PathOpenCmd(), s)) {
      // If command file missing for a while, no-op
      if(input_verbose_journal_logs) Print("[Slave] open_cmd.csv not found or not readable");
      return;
   }
   string fields[]; int n = StringSplit(TrimAll(s), ',', fields); if(n<11) {
      // malformed command; acknowledge failure
      string ackBad = StringFormat("1,%s,%I64d,%s,%s,%d,%d\n", "UNKNOWN", (long)g_seq, "N/A", "0.0", 0, 400);
      FileWriteAllAtomic(PathOpenAckSelf(), ackBad);
      LogEvent("OPEN_ACK_SLAVE", StringFormat("cmd_id=%s;ok=0;err=%d;reason=MALFORMED", "UNKNOWN", 400));
      if(input_verbose_journal_logs) Print("[Slave] Malformed open_cmd (n<11), wrote ACK fail 400");
      return;
   }
   string cmd_id = fields[1]; string pair_id = fields[3]; string sym=fields[4]; string mside=fields[5]; double lot_slave = StringToDouble(fields[7]);
   ulong created_ms = (ulong)StringToDouble(fields[9]); int expire_ms = (int)StringToInteger(fields[10]);
   // Idempotency: skip if already acknowledged this cmd
   string sAckOpen; if(FileReadAll(PathOpenAckSelf(), sAckOpen)) { string af[]; int an = StringSplit(TrimAll(sAckOpen), ',', af); if(an>=2 && af[1]==cmd_id) return; }
   // Reject a command that is already expired.
   ulong current_ms = NowMs();
   ulong age_ms = (current_ms >= created_ms) ? (current_ms - created_ms) : 0;
   if(age_ms > (ulong)expire_ms)
   {
      string ackExpired = StringFormat("1,%s,%I64d,%s,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", "0.0", 0, 408);
      FileWriteAllAtomic(PathOpenAckSelf(), ackExpired);
      LogEvent("OPEN_ACK_SLAVE", StringFormat("cmd_id=%s;ok=0;err=%d;reason=EXPIRED;age_ms=%I64u;expire_ms=%d", cmd_id, 408, age_ms, expire_ms));
      if(input_verbose_journal_logs) Print("[Slave] open_cmd expired cmd_id=", cmd_id, " age_ms=", age_ms, " expire_ms=", expire_ms);
      return;
   }
   // Safety: reject if master side field is not BUY/SELL
   if(mside != "BUY" && mside != "SELL")
   {
      string ackBad2 = StringFormat("1,%s,%I64d,%s,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", "0.0", 0, 462);
      FileWriteAllAtomic(PathOpenAckSelf(), ackBad2);
      LogEvent("OPEN_REJECT_INVALID_SIDE", StringFormat("cmd_id=%s;mside=%s", cmd_id, mside));
      return;
   }
   if(g_last_processed_open_cmd_id == cmd_id) return; g_last_processed_open_cmd_id = cmd_id; g_slave_last_open_ms = NowMs();
   // cache for display
   g_have_master_cmd = true;
   g_last_cmd_side = mside;
   g_last_cmd_lot_master = StringToDouble(fields[6]);
   g_last_cmd_lot_slave  = lot_slave;
   g_last_cmd_seen_ms = NowMs();
   if(n >= 13)
   {
      g_have_master_th = true;
      g_last_cmd_open_th = (int)StringToInteger(fields[11]);
      g_last_cmd_close_th = (int)StringToInteger(fields[12]);
   }
   else g_have_master_th = false;
   // cache for display
   g_have_master_cmd = true;
   g_last_cmd_side = mside;
   g_last_cmd_lot_master = StringToDouble(fields[6]);
   g_last_cmd_lot_slave  = lot_slave;
   g_last_cmd_seen_ms = NowMs();
   bool slaveBuy = (mside=="BUY")?false:true;
   if(DryEnabled())
   {
      if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
      { int latency = DryDelayMs(); if(latency>0) Sleep(latency); string ackSelf = StringFormat("1,%s,%I64d,%s,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", "0.0", 1, 0); FileWriteAllAtomic(PathOpenAckSelf(), ackSelf); if(input_verbose_journal_logs) Print("[Slave] DryRun ACK ok for cmd_id=", cmd_id); }
      return;
   }

   ulong tkt=0; double price=0.0; bool ok = PlaceOrder(slaveBuy, lot_slave, tkt, price);
   string ack = StringFormat("1,%s,%I64d,%s,%.5f,%d,%d\n", cmd_id, (long)g_seq, "N/A", price, ok?1:0, ok?0:(int)GetLastError());
   FileWriteAllAtomic(PathOpenAckSelf(), ack);
   LogEvent("OPEN_ACK_SLAVE", StringFormat("cmd_id=%s;ok=%d;price=%.5f;err=%d", cmd_id, ok?1:0, price, ok?0:(int)GetLastError()));
   if(ok){ PairMapSelfUpsert(pair_id, tkt); CacheUpsert(pair_id, tkt); WritePositions(); CompactPairMapSelf(); RebuildPairMapSelfFromCache(); WritePositions(); }
}

void SlaveProcessCloseCmd()
{
   if(g_role_conflict) return;
   if(input_role==ROLE_MASTER) return;
   // Account authorization check
   if(!IsTradeAuthorized()) return;
   string s; if(!FileReadAll(PathCloseCmd(), s)) return;
   string fields[]; int n = StringSplit(TrimAll(s), ',', fields); if(n<7) return;
   string cmd_id = fields[1]; string pair_id = fields[3]; ulong created_ms = (ulong)StringToDouble(fields[5]); int expire_ms=(int)StringToInteger(fields[6]);
   // Idempotency: skip if already acknowledged this close
   string sAckClose; if(FileReadAll(PathCloseAckSelf(), sAckClose)) { string af[]; int an = StringSplit(TrimAll(sAckClose), ',', af); if(an>=2 && af[1]==cmd_id) return; }
   if((NowMs()-created_ms) > (ulong)expire_ms)
   {
      // expired close commands are acknowledged to help master reconcile
      string ackExpired = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 205);
      FileWriteAllAtomic(PathCloseAckSelf(), ackExpired);
      return;
   }

   // Policy: ignore CLOSE_ONE from master to prevent premature unilateral close
   if(StringFind(fields[4], "CLOSE_ONE")==0)
   {
      LogEvent("CLOSE_ONE_IGNORED_POLICY", StringFormat("cmd_id=%s;pair_id=%s", cmd_id, pair_id));
      string ackIgnore = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 0, 461);
      FileWriteAllAtomic(PathCloseAckSelf(), ackIgnore);
      return;
   }

   if(g_last_processed_close_cmd_id == cmd_id) return; g_last_processed_close_cmd_id = cmd_id;

   if(DryEnabled())
   { if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){ int latency=DryDelayMs(); if(latency>0) Sleep(latency); string ackSelf=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0); FileWriteAllAtomic(PathCloseAckSelf(), ackSelf);} return; }

   bool ok = false;
   if(StringFind(fields[4], "CLOSE_ONE")==0)
   {
     LogEvent("SLAVE_CLOSE_ONE", StringFormat("cmd_id=%s;pair_id=%s;reason=%s", cmd_id, pair_id, fields[4]));
     ok = CloseSelfByPairId(pair_id);
     if(ok){ PairMapSelfDeleteByPairId(pair_id); WritePositions(); }
   }
   else
   {
     LogEvent("SLAVE_CLOSE_ALL", StringFormat("cmd_id=%s;reason=%s", cmd_id, fields[4]));
     ok = CloseAllByMagic();
     PairMapSelfClearAll();
     WritePositions();
   }
   string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError()); FileWriteAllAtomic(PathCloseAckSelf(), ack);
   LogEvent("CLOSE_ACK_SLAVE", StringFormat("cmd_id=%s;ok=%d;err=%d", cmd_id, ok?1:0, ok?0:(int)GetLastError()));
}

void WritePositions()
{
  // Track manual closes by detecting missing positions
  static int g_prev_position_count = -1;
  int current_count = 0;
  
  string mapContent; string mapLines[]; int mapLn = 0; if(FileReadAll(PathPairMapSelf(), mapContent)) mapLn = StringSplit(TrimAll(mapContent), '\n', mapLines);
  // Build quick cache map for lookup
  int cn = ArraySize(g_cache_pair_ids);
  string buf = "";
  int na_count = 0; // Track N/A pair_ids
  for(int i=PositionsTotal()-1; i>=0; --i)
  {
     ulong ticket = PositionGetTicket(i); if(!PositionSelectByTicket(ticket)) continue;
     if((string)PositionGetString(POSITION_SYMBOL)!=g_symbol) continue;
     if((long)PositionGetInteger(POSITION_MAGIC)!=g_magic) continue;
     string pid = "N/A";
     // Prefer in-memory cache first
     int cidx = CacheFindIndexByTicket(ticket); if(cidx>=0) pid = g_cache_pair_ids[cidx];
     for(int k=0;k<mapLn;k++){ string cols[]; int cn=StringSplit(TrimAll(mapLines[k]), ',', cols); if(cn>=2){ if((ulong)StringToInteger(cols[1])==ticket){ pid=cols[0]; break; } } }
     // Fallback: if still N/A, try newest position ticket mapping
     if(pid=="N/A")
     {
       ulong newest = GetNewestPositionTicket();
       if(newest==ticket)
       {
         for(int k=0;k<mapLn;k++){ string cols[]; int cn=StringSplit(TrimAll(mapLines[k]), ',', cols); if(cn>=2){ if((ulong)StringToInteger(cols[1])==ticket){ pid=cols[0]; break; } } }
       }
     }
     if(pid=="N/A") na_count++;
     long type = PositionGetInteger(POSITION_TYPE);
     string side = (type==POSITION_TYPE_BUY)?"BUY":"SELL";
     double vol = PositionGetDouble(POSITION_VOLUME);
     double price = PositionGetDouble(POSITION_PRICE_OPEN);
     buf += StringFormat("%s,%I64d,%s,%s,%.2f,%.5f\n", pid, (long)ticket, g_symbol, side, vol, price);
     current_count++;
  }
  
  // Log warning if N/A pair_ids detected
  if(na_count > 0)
  {
     LogEvent("WRITE_POSITIONS_NA_WARNING", StringFormat("role=%s;na_count=%d;total_positions=%d;cache_size=%d;map_lines=%d", 
               RoleName(), na_count, current_count, ArraySize(g_cache_pair_ids), mapLn));
  }
  
  // ENHANCED: Add stability check before detecting manual close to prevent false positives
  static ulong g_last_position_change_ms = 0;
  if(g_prev_position_count >= 0 && current_count < g_prev_position_count)
  {
     ulong now_ms = NowMs();
     
     // First time detecting drop - start stability timer
     if(g_last_position_change_ms == 0)
     {
        g_last_position_change_ms = now_ms;
        g_prev_position_count = current_count; // Update but don't log yet
        FileWriteAllAtomic(PathPositionsSelf(), buf);
        return;
     }
     
     // Only log manual close if drop persists for 3+ seconds
     if((now_ms - g_last_position_change_ms) >= 3000)
     {
        int closed_count = g_prev_position_count - current_count;
        LogEvent("MANUAL_CLOSE_DEBUG", StringFormat("role=%s;prev=%d;current=%d;total_pos=%d;symbol=%s;magic=%I64d", 
                 RoleName(), g_prev_position_count, current_count, PositionsTotal(), g_symbol, (long)g_magic));
        LogEvent("MANUAL_CLOSE_DETECTED", StringFormat("role=%s;closed_positions=%d;prev_count=%d;current_count=%d", 
                 RoleName(), closed_count, g_prev_position_count, current_count));
        g_last_position_change_ms = 0; // Reset for next detection
     }
  }
  else
  {
     g_last_position_change_ms = 0; // Reset when count stable or increasing
  }
  g_prev_position_count = current_count;
  
  FileWriteAllAtomic(PathPositionsSelf(), buf);
}

// -----------------------------
// Display Monitor
// -----------------------------
string OBJ_PREFIX = "EA_MS_LABEL_";
int    DISPLAY_FONT_SIZE = 9;
int    DISPLAY_LINE_SPACING = 16; // pixels per line
int    DISPLAY_X = 6;
int    DISPLAY_Y_BASE = 24; // top padding
int    DISPLAY_FIRST_LINE_OFFSET = 1; // shift first LINE_0 below MAIN
// Debug buttons geometry
int    BTN_X = 540;
int    BTN_Y1 = 24;
int    BTN_Y2 = 48;
int    BTN_W = 96;
int    BTN_H = 18;

// Sum Equity display geometry (beside debug buttons)
int    EQUITY_X = 650;
int    EQUITY_Y = 24;
int    EQUITY_W = 200;
int    EQUITY_H = 42;

// Close Only button geometry (below display monitor)
int    CLOSE_ONLY_BTN_X = 6;
int    CLOSE_ONLY_BTN_Y = 240; // Will be adjusted dynamically based on monitor height
int    CLOSE_ONLY_BTN_W = 120;
int    CLOSE_ONLY_BTN_H = 24;
// Reset Stats button geometry (same row as Close Only)
int    RESET_BTN_W = 120;
int    RESET_BTN_H = 24;

int CooldownRemainSeconds()
{
   if(!(input_role==ROLE_MASTER)) return -1;
   if(g_last_open_time<=0) return 0;
   int elapsed = (int)(TimeCurrent() - g_last_open_time);
   int remain = GetEffectiveOpenCooldownSeconds() - elapsed;
   if(remain < 0) remain = 0;
   return remain;
}

void DisplayClearAll()
{
   for(int i=ObjectsTotal(0)-1; i>=0; --i)
   {
      string nm = ObjectName(0, i);
      if(StringFind(nm, OBJ_PREFIX) == 0)
         ObjectDelete(0, nm);
   }
}

void DisplayInit()
{
   // Clear and recreate for stable z-order
   DisplayClearAll();
   // Background
   string bg = OBJ_PREFIX + "BG";
   ObjectCreate(0, bg, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, bg, OBJPROP_CORNER, 0);
   ObjectSetInteger(0, bg, OBJPROP_XDISTANCE, 0);
   ObjectSetInteger(0, bg, OBJPROP_YDISTANCE, 0);
   ObjectSetInteger(0, bg, OBJPROP_XSIZE, input_display_width_pixels);
   ObjectSetInteger(0, bg, OBJPROP_YSIZE, 210);
   ObjectSetInteger(0, bg, OBJPROP_COLOR, clrWhite);
   ObjectSetInteger(0, bg, OBJPROP_BACK, false);
   // Title
   string name = OBJ_PREFIX + "MAIN";
   ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, name, OBJPROP_CORNER, 0);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, DISPLAY_X);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, DISPLAY_Y_BASE);
   ObjectSetString(0, name, OBJPROP_TEXT, "### Display Monitor ###");
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 9);
   ObjectSetString(0, name, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, name, OBJPROP_COLOR, clrBlack);

   // Debug buttons (Master only)
   if(input_debug_buttons_enabled && (input_role==ROLE_MASTER))
   {
      string b1 = OBJ_PREFIX + "BTN_OPEN";
      ObjectCreate(0, b1, OBJ_BUTTON, 0, 0, 0);
      ObjectSetInteger(0, b1, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, b1, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X);
      ObjectSetInteger(0, b1, OBJPROP_YDISTANCE, CLOSE_ONLY_BTN_Y + CLOSE_ONLY_BTN_H + 8);
      ObjectSetInteger(0, b1, OBJPROP_XSIZE, BTN_W);
      ObjectSetInteger(0, b1, OBJPROP_YSIZE, BTN_H);
      ObjectSetString(0, b1, OBJPROP_TEXT, "Open Now");
      ObjectSetInteger(0, b1, OBJPROP_FONTSIZE, 8);

      string b2 = OBJ_PREFIX + "BTN_CLOSE";
      ObjectCreate(0, b2, OBJ_BUTTON, 0, 0, 0);
      ObjectSetInteger(0, b2, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, b2, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + BTN_W + 10);
      ObjectSetInteger(0, b2, OBJPROP_YDISTANCE, CLOSE_ONLY_BTN_Y + CLOSE_ONLY_BTN_H + 8);
      ObjectSetInteger(0, b2, OBJPROP_XSIZE, BTN_W);
      ObjectSetInteger(0, b2, OBJPROP_YSIZE, BTN_H);
      ObjectSetString(0, b2, OBJPROP_TEXT, "Close Now");
      ObjectSetInteger(0, b2, OBJPROP_FONTSIZE, 8);
      
      // Sum Equity Display (below debug buttons)
      string eq_bg = OBJ_PREFIX + "EQUITY_BG";
      ObjectCreate(0, eq_bg, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, eq_bg, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, eq_bg, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X);
      ObjectSetInteger(0, eq_bg, OBJPROP_YDISTANCE, CLOSE_ONLY_BTN_Y + CLOSE_ONLY_BTN_H + 8 + BTN_H + 8);
      ObjectSetInteger(0, eq_bg, OBJPROP_XSIZE, EQUITY_W);
      ObjectSetInteger(0, eq_bg, OBJPROP_YSIZE, EQUITY_H);
      ObjectSetInteger(0, eq_bg, OBJPROP_COLOR, clrLightGray);
      ObjectSetInteger(0, eq_bg, OBJPROP_BACK, false);
      
      string eq_label = OBJ_PREFIX + "EQUITY_LABEL";
      ObjectCreate(0, eq_label, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, eq_label, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, eq_label, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
      ObjectSetInteger(0, eq_label, OBJPROP_YDISTANCE, CLOSE_ONLY_BTN_Y + CLOSE_ONLY_BTN_H + 8 + BTN_H + 8 + 5);
      ObjectSetString(0, eq_label, OBJPROP_TEXT, "Profit");
      ObjectSetInteger(0, eq_label, OBJPROP_FONTSIZE, 9);
      ObjectSetString(0, eq_label, OBJPROP_FONT, "Arial Bold");
      ObjectSetInteger(0, eq_label, OBJPROP_COLOR, clrBlack);
      
      string eq_value = OBJ_PREFIX + "EQUITY_VALUE";
      ObjectCreate(0, eq_value, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, eq_value, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, eq_value, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
      ObjectSetInteger(0, eq_value, OBJPROP_YDISTANCE, CLOSE_ONLY_BTN_Y + CLOSE_ONLY_BTN_H + 8 + BTN_H + 8 + 22);
      ObjectSetString(0, eq_value, OBJPROP_TEXT, "$0.00");
      ObjectSetInteger(0, eq_value, OBJPROP_FONTSIZE, 12);
      ObjectSetString(0, eq_value, OBJPROP_FONT, "Arial Bold");
      ObjectSetInteger(0, eq_value, OBJPROP_COLOR, clrDarkGreen);
      
      // Realtime diffOpen/diffClose labels and values (below Profit)
      int diff_base_y = CLOSE_ONLY_BTN_Y + CLOSE_ONLY_BTN_H + 8 + BTN_H + 8 + EQUITY_H + 8;

      // Background for diff section (white)
      string diff_bg = OBJ_PREFIX + "DIFF_BG";
      ObjectCreate(0, diff_bg, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, diff_bg, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, diff_bg, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X);
      ObjectSetInteger(0, diff_bg, OBJPROP_YDISTANCE, diff_base_y - 6);
      ObjectSetInteger(0, diff_bg, OBJPROP_XSIZE, EQUITY_W);
      ObjectSetInteger(0, diff_bg, OBJPROP_YSIZE, 44);
      ObjectSetInteger(0, diff_bg, OBJPROP_COLOR, clrWhite);
      ObjectSetInteger(0, diff_bg, OBJPROP_BACK, false);
      
      string dopen_label = OBJ_PREFIX + "DIFF_OPEN_LABEL";
      ObjectCreate(0, dopen_label, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, dopen_label, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, dopen_label, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
      ObjectSetInteger(0, dopen_label, OBJPROP_YDISTANCE, diff_base_y);
      ObjectSetString(0, dopen_label, OBJPROP_TEXT, "diffOpen");
      ObjectSetInteger(0, dopen_label, OBJPROP_FONTSIZE, 9);
      ObjectSetString(0, dopen_label, OBJPROP_FONT, "Arial Bold");
      ObjectSetInteger(0, dopen_label, OBJPROP_COLOR, clrBlack);

      string dopen_value = OBJ_PREFIX + "DIFF_OPEN_VALUE";
      ObjectCreate(0, dopen_value, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, dopen_value, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, dopen_value, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 70);
      ObjectSetInteger(0, dopen_value, OBJPROP_YDISTANCE, diff_base_y);
      ObjectSetString(0, dopen_value, OBJPROP_TEXT, "0.0");
      ObjectSetInteger(0, dopen_value, OBJPROP_FONTSIZE, 12);
      ObjectSetString(0, dopen_value, OBJPROP_FONT, "Arial Bold");
      ObjectSetInteger(0, dopen_value, OBJPROP_COLOR, clrBlack);

      string dclose_label = OBJ_PREFIX + "DIFF_CLOSE_LABEL";
      ObjectCreate(0, dclose_label, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, dclose_label, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, dclose_label, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
      ObjectSetInteger(0, dclose_label, OBJPROP_YDISTANCE, diff_base_y + 20);
      ObjectSetString(0, dclose_label, OBJPROP_TEXT, "diffClose");
      ObjectSetInteger(0, dclose_label, OBJPROP_FONTSIZE, 9);
      ObjectSetString(0, dclose_label, OBJPROP_FONT, "Arial Bold");
      ObjectSetInteger(0, dclose_label, OBJPROP_COLOR, clrBlack);

      string dclose_value = OBJ_PREFIX + "DIFF_CLOSE_VALUE";
      ObjectCreate(0, dclose_value, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, dclose_value, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, dclose_value, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 70);
      ObjectSetInteger(0, dclose_value, OBJPROP_YDISTANCE, diff_base_y + 20);
      ObjectSetString(0, dclose_value, OBJPROP_TEXT, "0.0");
      ObjectSetInteger(0, dclose_value, OBJPROP_FONTSIZE, 12);
      ObjectSetString(0, dclose_value, OBJPROP_FONT, "Arial Bold");
      ObjectSetInteger(0, dclose_value, OBJPROP_COLOR, clrBlack);
   }

   // Close Only button (Master only)
   if(input_role==ROLE_MASTER)
   {
      string b3 = OBJ_PREFIX + "BTN_CLOSE_ONLY";
      ObjectCreate(0, b3, OBJ_BUTTON, 0, 0, 0);
      ObjectSetInteger(0, b3, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, b3, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X);
      ObjectSetInteger(0, b3, OBJPROP_YDISTANCE, CLOSE_ONLY_BTN_Y);
      ObjectSetInteger(0, b3, OBJPROP_XSIZE, CLOSE_ONLY_BTN_W);
      ObjectSetInteger(0, b3, OBJPROP_YSIZE, CLOSE_ONLY_BTN_H);
      ObjectSetInteger(0, b3, OBJPROP_BGCOLOR, g_close_only_mode ? clrRed : clrWhite);
      ObjectSetString(0, b3, OBJPROP_TEXT, "Close Only");
      ObjectSetInteger(0, b3, OBJPROP_FONTSIZE, 9);
      ObjectSetString(0, b3, OBJPROP_FONT, "Arial");
      ObjectSetInteger(0, b3, OBJPROP_COLOR, clrBlack);
      // Optional Reset Stats button next to Close Only
      if(input_reset_stats_button_enabled)
      {
         string b4 = OBJ_PREFIX + "BTN_RESET_STATS";
         ObjectCreate(0, b4, OBJ_BUTTON, 0, 0, 0);
         ObjectSetInteger(0, b4, OBJPROP_CORNER, 0);
         ObjectSetInteger(0, b4, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + CLOSE_ONLY_BTN_W + 10);
         ObjectSetInteger(0, b4, OBJPROP_YDISTANCE, CLOSE_ONLY_BTN_Y);
         ObjectSetInteger(0, b4, OBJPROP_XSIZE, RESET_BTN_W);
         ObjectSetInteger(0, b4, OBJPROP_YSIZE, RESET_BTN_H);
         ObjectSetInteger(0, b4, OBJPROP_BGCOLOR, clrWhite);
         ObjectSetString(0, b4, OBJPROP_TEXT, "Reset Stats");
         ObjectSetInteger(0, b4, OBJPROP_FONTSIZE, 9);
         ObjectSetString(0, b4, OBJPROP_FONT, "Arial");
         ObjectSetInteger(0, b4, OBJPROP_COLOR, clrBlack);
      }
   }
}

void DisplaySetLine(const int idx, const string text)
{
   string name = OBJ_PREFIX + "LINE_" + IntegerToString(idx);
   if(ObjectFind(0, name) == -1)
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, 0);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, DISPLAY_X);
   }
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, DISPLAY_Y_BASE + (idx+DISPLAY_FIRST_LINE_OFFSET)*DISPLAY_LINE_SPACING);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, DISPLAY_FONT_SIZE);
   ObjectSetString(0, name, OBJPROP_FONT, "Arial");
   ObjectSetInteger(0, name, OBJPROP_COLOR, clrBlack);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
}

// Soft-wrap a long text into multiple Display lines to avoid clipping
int EstimateMaxCharsPerLine()
{
   int pad = DISPLAY_X + 10; // left padding plus small right padding
   int w = input_display_width_pixels - pad;
   int approxCharPx = 6; // Approx width per character for Arial size 9
   if(w < 80) w = 80;
   return w / approxCharPx;
}

// Returns next line index after writing wrapped segments
int DisplaySetWrappedLines(int lineIndex, const string text)
{
   int maxChars = EstimateMaxCharsPerLine();
   string remaining = text;
   while(StringLen(remaining) > 0)
   {
      int len = StringLen(remaining);
      if(len <= maxChars)
      {
         DisplaySetLine(lineIndex++, remaining);
         break;
      }
      int cut = maxChars;
      for(int i=cut; i>0; --i)
      {
         if(StringGetCharacter(remaining, i-1) == ' '){ cut = i; break; }
      }
      if(cut <= 0 || cut > len) cut = maxChars;
      string part = StringSubstr(remaining, 0, cut);
      DisplaySetLine(lineIndex++, part);
      StringTrimLeft(remaining); // ensure no leading spaces after substr
      remaining = TrimAll(StringSubstr(remaining, cut));
   }
   return lineIndex;
}

void DisplayTrimLines(const int keep)
{
   for(int i=keep; i<g_display_last_lines; ++i)
   {
      string name = OBJ_PREFIX + "LINE_" + IntegerToString(i);
      if(ObjectFind(0, name) != -1) ObjectDelete(0, name);
   }
   g_display_last_lines = keep;
}

// Auto-detect initial capital from first available balance readings
void AutoDetectInitialCapital()
{
   if(g_auto_capital_detected) return;
   if(input_initial_capital_usd > 0.0) return; // User has set manual value
   
   double master_balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double slave_balance = 0.0;
   ulong slave_ts = 0;
   bool slave_ok = ReadPeerBalanceFresh(slave_balance, slave_ts);
   
   // Only auto-detect when we have both master and slave balance
   if(master_balance > 0.0 && slave_ok && slave_balance > 0.0)
   {
      g_auto_initial_capital = master_balance + slave_balance;
      g_auto_capital_detected = true;
      if(input_verbose_journal_logs)
         Print("Auto-detected initial capital: $", DoubleToString(g_auto_initial_capital, 2), 
               " (M:$", DoubleToString(master_balance, 2), " + S:$", DoubleToString(slave_balance, 2), ")");
   }
}

// Get effective initial capital (manual or auto-detected)
double GetEffectiveInitialCapital()
{
   if(input_initial_capital_usd > 0.0) return input_initial_capital_usd;
   return g_auto_initial_capital;
}

// Update cached slave balance if fresh data is available
void UpdateCachedSlaveBalance()
{
   double slave_balance = 0.0;
   ulong slave_ts = 0;
   bool slave_ok = ReadPeerBalanceFresh(slave_balance, slave_ts);
   
   if(slave_ok && slave_balance > 0.0)
   {
      g_cached_slave_balance = slave_balance;
      g_has_slave_balance = true;
   }
}

// Get fresh equity from peer account status file
bool ReadPeerEquityFresh(double &equity_out, ulong &ts_out)
{
   equity_out = 0.0; ts_out = 0;
   string s; if(!FileReadAll(PathAccountStatusPeer(), s)) return false;
   string f[]; int n = StringSplit(TrimAll(s), ',', f);
   if(n<4) return false;
   // format: version,balance,equity,updated_ms
   equity_out = StringToDouble(f[2]);
   ts_out = (ulong)StringToDouble(f[3]);
   // freshness: require within EffectiveHeartbeatTimeoutMs
   if((NowMs()-ts_out) > (ulong)EffectiveHeartbeatTimeoutMs()) return false;
   return true;
}

// Update cached slave equity if fresh data is available
void UpdateCachedSlaveEquity()
{
   double slave_equity = 0.0;
   ulong slave_ts = 0;
   bool slave_ok = ReadPeerEquityFresh(slave_equity, slave_ts);
   if(slave_ok && slave_equity > 0.0)
   {
      g_cached_slave_equity = slave_equity;
      g_has_slave_equity = true;
   }
}

// Get cached slave equity (returns last known value, never shows STALE)
double GetCachedSlaveEquity()
{
   return g_has_slave_equity ? g_cached_slave_equity : 0.0;
}

// Get sum of master and slave equity (realtime)
double GetSumEquity()
{
   double master_equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double slave_equity = 0.0;
   ulong slave_ts = 0;
   
   // Prefer fresh equity; when fresh, also refresh cache
   if(ReadPeerEquityFresh(slave_equity, slave_ts))
   {
      if(slave_equity > 0.0)
      {
         g_cached_slave_equity = slave_equity;
         g_has_slave_equity = true;
      }
      return master_equity + slave_equity;
   }
   
   // Fallback to cached slave equity to avoid flicker when peer inactive
   if(g_has_slave_equity)
      return master_equity + g_cached_slave_equity;
   
   // If no cache yet, return only master equity
   return master_equity;
}

// Get cached slave balance (returns last known value, never shows STALE)
double GetCachedSlaveBalance()
{
   return g_has_slave_balance ? g_cached_slave_balance : 0.0;
}

// Update Sum Profit Display only (for OnTick primary + OnTimer backup)
void UpdateProfitDisplay()
{
   if(!input_debug_buttons_enabled || input_role!=ROLE_MASTER) return;
   
   string eq_value = OBJ_PREFIX + "EQUITY_VALUE";
   if(ObjectFind(0, eq_value) != -1)
   {
      // Keep caches fresh opportunistically
      UpdateCachedSlaveEquity();
      UpdateCachedSlaveBalance();

      // Realtime sums
      double master_equity = AccountInfoDouble(ACCOUNT_EQUITY);
      double master_balance = AccountInfoDouble(ACCOUNT_BALANCE);
      double slave_equity = 0.0; ulong slave_eq_ts = 0; bool eq_ok = ReadPeerEquityFresh(slave_equity, slave_eq_ts);
      double slave_balance = 0.0; ulong slave_bal_ts = 0; bool bal_ok = ReadPeerBalanceFresh(slave_balance, slave_bal_ts);
      if(!eq_ok && g_has_slave_equity) slave_equity = g_cached_slave_equity;
      if(!bal_ok && g_has_slave_balance) slave_balance = g_cached_slave_balance;

      double sum_equity = master_equity + slave_equity;
      double sum_balance = master_balance + slave_balance;
      double profit_value = sum_equity - sum_balance;

      // Color by PnL
      color profit_color = (profit_value>0.0? clrDarkGreen : (profit_value<0.0? clrDarkRed : clrBlack));
      string profit_text = StringFormat("$%.2f", profit_value);
      ObjectSetString(0, eq_value, OBJPROP_TEXT, profit_text);
      ObjectSetInteger(0, eq_value, OBJPROP_COLOR, profit_color);
   }
}

// Update display peer status with stability check
void UpdateDisplayPeerStatus()
{
   // ต้องการ stability: g_peer_alive ต้องเป็นค่าเดียวกัน 3 ครั้งติดต่อกัน
   static bool last_peer_alive = false;
   
   if(g_peer_alive == last_peer_alive)
   {
      g_display_stability_count++;
   }
   else
   {
      g_display_stability_count = 1;
      last_peer_alive = g_peer_alive;
   }
   
   // อัปเดต display value เฉพาะเมื่อ stable
   if(g_display_stability_count >= DISPLAY_STABILITY_THRESHOLD)
   {
      g_display_peer_alive = g_peer_alive;
   }
}

// Update Diff Values Display only (for OnTick - high frequency)
void UpdateDiffDisplay()
{
   if(!input_debug_buttons_enabled || input_role!=ROLE_MASTER) return;
   
   string dopen_value = OBJ_PREFIX + "DIFF_OPEN_VALUE";
   string dclose_value = OBJ_PREFIX + "DIFF_CLOSE_VALUE";

   if(input_master_side == SIDE_AUTO && !g_auto_side_locked)
   {
      double dOpenBuy  = DiffOpenPointsFor(true);
      double dOpenSell = DiffOpenPointsFor(false);
      double dCloseBuy  = DiffClosePointsFor(true);
      double dCloseSell = DiffClosePointsFor(false);
      color cOpenBuy  = (dOpenBuy>0.0? clrDarkGreen : (dOpenBuy<0.0? clrRed : clrBlack));
      color cOpenSell = (dOpenSell>0.0? clrDarkGreen : (dOpenSell<0.0? clrRed : clrBlack));
      if(ObjectFind(0, dopen_value) != -1)
      {
         ObjectSetString(0, dopen_value, OBJPROP_TEXT, StringFormat("B:%.1f S:%.1f", dOpenBuy, dOpenSell));
         ObjectSetInteger(0, dopen_value, OBJPROP_COLOR, (dOpenBuy>=dOpenSell?cOpenBuy:cOpenSell));
      }
      if(ObjectFind(0, dclose_value) != -1)
      {
         ObjectSetString(0, dclose_value, OBJPROP_TEXT, StringFormat("B:%.1f S:%.1f", dCloseBuy, dCloseSell));
         ObjectSetInteger(0, dclose_value, OBJPROP_COLOR, clrGray);
      }
      return;
   }

   double dOpen = DiffOpenPoints();
   double dClose = DiffClosePoints();
   color dOpenColor = (dOpen>0.0? clrDarkGreen : (dOpen<0.0? clrRed : clrBlack));
   color dCloseColor = (dClose>0.0? clrDarkGreen : (dClose<0.0? clrRed : clrBlack));
   if(ObjectFind(0, dopen_value) != -1)
   {
      ObjectSetString(0, dopen_value, OBJPROP_TEXT, StringFormat("%.1f", dOpen));
      ObjectSetInteger(0, dopen_value, OBJPROP_COLOR, dOpenColor);
   }
   if(ObjectFind(0, dclose_value) != -1)
   {
      ObjectSetString(0, dclose_value, OBJPROP_TEXT, StringFormat("%.1f", dClose));
      ObjectSetInteger(0, dclose_value, OBJPROP_COLOR, dCloseColor);
   }
}

void DisplayUpdate()
{
   // เรียกใช้ stability check ก่อน
   UpdateDisplayPeerStatus();
   
   string role = (input_role==ROLE_MASTER)?"MASTER":"SLAVE";
   int spread = SpreadPointsSelf();
   double dOpenBuy=0, dOpenSell=0, dCloseBuy=0, dCloseSell=0;
   bool autoSearching = (input_master_side == SIDE_AUTO && !g_auto_side_locked);
   if(autoSearching)
   {
      dOpenBuy  = DiffOpenPointsFor(true);
      dOpenSell = DiffOpenPointsFor(false);
      dCloseBuy  = DiffClosePointsFor(true);
      dCloseSell = DiffClosePointsFor(false);
   }
   double dOpen = DiffOpenPoints();
   double dClose = DiffClosePoints();
   double aOpen = input_avg_filter_enabled ? SmoothedOpenDiff(dOpen) : dOpen;
   double aClose = input_avg_filter_enabled ? SmoothedCloseDiff(dClose) : dClose;
   int line = 0;
   DisplaySetLine(line++, StringFormat("role=%s  channel=%s  symbol=%s", role, input_channel_id, g_symbol));
   line = DisplaySetWrappedLines(line, StringFormat("sync_path=%s", PathChannelRootAbs()));
   
   // ใช้ค่าที่ stable แทน
   string syncTxt = g_display_peer_alive ? "OK" : "WAITING";
   string activeTxt = g_display_peer_alive ? "YES" : "NO";
   ulong now_display = NowMs();
   int hb_age = (int)((now_display >= g_peer_hb_ms) ? (now_display - g_peer_hb_ms) : 0);
   
   // เพิ่มข้อมูล debug
   string debug_info = StringFormat(" (raw=%s,fails=%d)", 
                                   g_peer_alive?"T":"F", 
                                   g_heartbeat_consecutive_fails);
   
   DisplaySetLine(line++, StringFormat("sync=%s  peer_hb_age=%dms  active=%s%s", 
                                      syncTxt, hb_age, activeTxt, debug_info));
   if(input_role==ROLE_MASTER)
   {
      string masterSideStr;
      if(input_master_side == SIDE_AUTO)
         masterSideStr = g_auto_side_locked ? StringFormat("AUTO(%s)", (g_effective_master_side==SIDE_BUY?"BUY":"SELL")) : "AUTO(SEARCHING)";
      else
         masterSideStr = (g_effective_master_side==SIDE_BUY) ? "BUY" : "SELL";
      DisplaySetLine(line++, StringFormat("lot(m/s)=%.2f/%.2f  side(M)=%s", input_lot_master, input_lot_slave, masterSideStr));
      DisplaySetLine(line++, StringFormat("open_th(init)=%d  open_th(cur)=%d  close_th(init)=%d  close_th(cur)=%d  spread=%d", input_open_threshold_points, GetOpenThresholdPoints(), input_close_threshold_points, GetCloseThresholdPoints(), spread));
      int cd = CooldownRemainSeconds(); string cdLeft = (cd>=0)? IntegerToString(cd):"-";
      int closeLeft = -1; if(g_last_pair_both_open_time>0){ int el=(int)(TimeCurrent()-g_last_pair_both_open_time); int rem=GetEffectiveCloseCooldownSeconds()-el; if(rem<0) rem=0; closeLeft=rem; }
      // Split into two lines to avoid clipping on narrow charts
      if(input_show_cooldown_info)
         DisplaySetLine(line++, StringFormat("open_cooldown=%ds left=%s  close_cooldown=%ds left=%s",
            GetEffectiveOpenCooldownSeconds(), cdLeft, GetEffectiveCloseCooldownSeconds(), (closeLeft>=0?IntegerToString(closeLeft):"0")));
      DisplaySetLine(line++, StringFormat("max_pairs=%d  open_now=%d", input_max_open_pairs, CountOpenPairs()));
      
      // Performance Metrics
         double success_rate = (g_total_opens>0) ? ((double)g_successful_opens / g_total_opens * 100.0) : 0.0;
         ulong avg_ack = (g_total_opens>0) ? g_avg_ack_time_ms : 0;
         DisplaySetLine(line++, StringFormat("Success Rate: %.1f%% (%I64u/%I64u) AvgAck: %I64ums", 
                        success_rate, g_successful_opens, g_total_opens, avg_ack));
         DisplaySetLine(line++, StringFormat("Rollbacks: %I64u", g_rollback_count));
      
   }
   else
   {
      if(!g_have_master_cmd) ReadMasterConfigForSlave();
      if(g_have_master_cmd)
      {
         if(g_last_cmd_side == "AUTO")
            DisplaySetLine(line++, StringFormat("lot(M/S)=%.2f/%.2f  side=AUTO(SEARCHING)", g_last_cmd_lot_master, g_last_cmd_lot_slave));
         else
         {
            string sideS = (g_last_cmd_side=="BUY")?"SELL":"BUY";
            DisplaySetLine(line++, StringFormat("lot(M/S)=%.2f/%.2f  side(S)=%s", g_last_cmd_lot_master, g_last_cmd_lot_slave, sideS));
         }
         if(g_have_master_th)
            DisplaySetLine(line++, StringFormat("th(M): open=%d close=%d", g_last_cmd_open_th, g_last_cmd_close_th));
      }
      DisplaySetLine(line++, StringFormat("spread=%d", spread));
      int closeLeftS=-1; if(g_last_pair_both_open_time>0){ int el=(int)(TimeCurrent()-g_last_pair_both_open_time); int rem=g_master_close_cooldown_seconds-el; if(rem<0) rem=0; closeLeftS=rem; }
      DisplaySetLine(line++, StringFormat("close_cooldown=%ds left=%s", g_master_close_cooldown_seconds, (closeLeftS>=0?IntegerToString(closeLeftS):"-")));
   }
   if(input_role==ROLE_MASTER)
   {
      string modeStr = "";
      if(input_time_gate_enabled)
         modeStr = StringFormat("TIME GATE | Open=%dms Close=%dms H=%dpt Timeout=%dms",
                               input_time_gate_open_ms, input_time_gate_close_ms,
                               input_time_gate_hysteresis_offset, input_time_gate_timeout_ms);
      else if(input_avg_filter_enabled)
         modeStr = StringFormat("AVG ON | EMA-%d%s | H=%d E=%d CF=%d CD=%dms",
                               input_avg_period, (input_use_prefilter_median?StringFormat(" + Med-%d", input_prefilter_window):""),
                               input_diff_hysteresis_points, input_epsilon_diff_points, input_confirm_ticks, input_avg_signal_cooldown_ms);
      else if(input_raw_stability_enabled)
         modeStr = StringFormat("RAW STABILITY | Ticks=%d Offset=%d Timeout=%dms", 
                               input_raw_stability_ticks, input_raw_hysteresis_offset, input_raw_stability_timeout_ms);
      else
         modeStr = "SIMPLE | RealOnly";

      // Add Zone Stability status to mode string
      if(input_zone_stability_enabled)
      {
         double pos_th_open = GetOpenThresholdPoints() * 0.5;
         double pos_th_close = GetCloseThresholdPoints() * 0.5;
         modeStr += StringFormat(" + ZONE(T=%d P=%.1f/%.1f N=%d)", input_zone_stability_ticks, pos_th_open, pos_th_close, input_zone_negative_threshold);
      }

      DisplaySetLine(line++, modeStr);
      
      // Display Zone Stability status
      if(input_zone_stability_enabled)
      {
         string zoneOpenStatus = g_open_zone_stable ? "STABLE" : 
            StringFormat("BUILDING(+%d/-%d)", g_open_positive_count, g_open_negative_count);
         string zoneCloseStatus = g_close_zone_stable ? "STABLE" : 
            StringFormat("BUILDING(+%d/-%d)", g_close_positive_count, g_close_negative_count);
         
         DisplaySetLine(line++, StringFormat("Zone: Open=%s Close=%s", zoneOpenStatus, zoneCloseStatus));
      }
      
      // Enhanced status display with detailed info
      if(autoSearching)
      {
         DisplaySetLine(line++, StringFormat("Open(B):%.1f  Open(S):%.1f  Thr=%d", dOpenBuy, dOpenSell, GetOpenThresholdPoints()));
         DisplaySetLine(line++, StringFormat("Close(B):%.1f  Close(S):%.1f  Thr=%d", dCloseBuy, dCloseSell, GetCloseThresholdPoints()));
      }
      else if(input_avg_filter_enabled)
      {
         double thrOpenEff = (double)(GetOpenThresholdPoints() + input_diff_hysteresis_points);
         double thrCloseEff = (double)(GetCloseThresholdPoints() + input_diff_hysteresis_points);
         
         // Open status with detailed info
         string stOpen = "READY";
         string openDetail = "";
         if(g_open_pending)
         {
            ulong timeLeft = (g_open_deadline_ms > NowMs()) ? (g_open_deadline_ms - NowMs()) : 0;
            double needReal = input_real_confirm_enabled ? 
               (MathMax(g_open_snapshot_avg, thrOpenEff) + (double)input_epsilon_diff_points) : thrOpenEff;
            stOpen = StringFormat("PENDING %d/%d (%.0fms)", g_open_ok_count, input_confirm_ticks, timeLeft);
            openDetail = StringFormat(" Need: Avg>=%.1f Real>=%.1f", thrOpenEff, needReal);
         }
         else if(aOpen >= thrOpenEff)
         {
            stOpen = "AVG_TRIGGERED";
            openDetail = StringFormat(" AvgOK: %.1f>=%.1f", aOpen, thrOpenEff);
         }
         
         // Close status with detailed info  
         string stClose = "READY";
         string closeDetail = "";
         if(g_close_pending)
         {
            ulong timeLeft = (g_close_deadline_ms > NowMs()) ? (g_close_deadline_ms - NowMs()) : 0;
            double needReal = input_real_confirm_enabled ? 
               (MathMax(g_close_snapshot_avg, thrCloseEff) + (double)input_epsilon_diff_points) : thrCloseEff;
            stClose = StringFormat("PENDING %d/%d (%.0fms)", g_close_ok_count, input_confirm_ticks, timeLeft);
            closeDetail = StringFormat(" Need: Avg>=%.1f Real>=%.1f", thrCloseEff, needReal);
         }
         else if(aClose >= thrCloseEff)
         {
            stClose = "AVG_TRIGGERED";
            closeDetail = StringFormat(" AvgOK: %.1f>=%.1f", aClose, thrCloseEff);
         }
         
         DisplaySetLine(line++, StringFormat("Open: Real=%.1f Avg=%.1f Thr(init=%d)+H=%d => %.0f | %s", 
            dOpen, aOpen, input_open_threshold_points, input_diff_hysteresis_points, thrOpenEff, stOpen));
         if(openDetail != "") DisplaySetLine(line++, "  " + openDetail);
         
         DisplaySetLine(line++, StringFormat("Close: Real=%.1f Avg=%.1f Thr(init=%d)+H=%d => %.0f | %s", 
            dClose, aClose, input_close_threshold_points, input_diff_hysteresis_points, thrCloseEff, stClose));
         if(closeDetail != "") DisplaySetLine(line++, "  " + closeDetail);
         
         // Signal cooldown status
         if(input_avg_signal_cooldown_ms > 0)
         {
            ulong openCooldown = (NowMs() > g_last_avg_open_signal_ms) ? 
               (NowMs() - g_last_avg_open_signal_ms) : 0;
            ulong closeCooldown = (NowMs() > g_last_avg_close_signal_ms) ? 
               (NowMs() - g_last_avg_close_signal_ms) : 0;
            string cooldownStatus = "";
            if(openCooldown < input_avg_signal_cooldown_ms)
               cooldownStatus += StringFormat("OpenCD:%dms ", (int)(input_avg_signal_cooldown_ms - openCooldown));
            if(closeCooldown < input_avg_signal_cooldown_ms)
               cooldownStatus += StringFormat("CloseCD:%dms", (int)(input_avg_signal_cooldown_ms - closeCooldown));
            if(cooldownStatus != "") DisplaySetLine(line++, "Signal Cooldown: " + cooldownStatus);
         }
      }
      else if(input_raw_stability_enabled)
      {
         // Raw stability status display with realtime count
         string stOpen = "READY";
         string stClose = "READY";
         
         if(g_raw_open_pending)
         {
            int timeLeft = (int)((g_raw_open_start_ms + (ulong)input_raw_stability_timeout_ms > NowMs()) ? 
                                (g_raw_open_start_ms + (ulong)input_raw_stability_timeout_ms - NowMs()) : 0);
            stOpen = StringFormat("COUNT %d/%d (%.0fms)", g_raw_open_stable_count, input_raw_stability_ticks, timeLeft);
         }
         else if(dOpen >= GetOpenThresholdPoints())
         {
            stOpen = "TRIGGERED";
         }
         
         if(g_raw_close_pending)
         {
            int timeLeft = (int)((g_raw_close_start_ms + (ulong)input_raw_stability_timeout_ms > NowMs()) ? 
                                (g_raw_close_start_ms + (ulong)input_raw_stability_timeout_ms - NowMs()) : 0);
            stClose = StringFormat("COUNT %d/%d (%.0fms)", g_raw_close_stable_count, input_raw_stability_ticks, timeLeft);
         }
         else if(dClose >= GetCloseThresholdPoints())
         {
            stClose = "TRIGGERED";
         }
         
         // Show realtime diff and count status prominently
         DisplaySetLine(line++, StringFormat("Open: %.1f (Thr=%d Reset=%d) | %s", 
            dOpen, GetOpenThresholdPoints(), (GetOpenThresholdPoints() - input_raw_hysteresis_offset), stOpen));
         DisplaySetLine(line++, StringFormat("Close: %.1f (Thr=%d Reset=%d) | %s", 
            dClose, GetCloseThresholdPoints(), (GetCloseThresholdPoints() - input_raw_hysteresis_offset), stClose));
      }
      else
      {
         // Simple display for non-averaging mode
         string stOpen = "READY";
         string stClose = "READY";
         DisplaySetLine(line++, StringFormat("Open: Real=%.1f Thr=%d|init=%d | %s", dOpen, GetOpenThresholdPoints(), input_open_threshold_points, stOpen));
         DisplaySetLine(line++, StringFormat("Close: Real=%.1f Thr=%d|init=%d | %s", dClose, GetCloseThresholdPoints(), input_close_threshold_points, stClose));
      }
   }
         else
      {
         // Simple display for Slave or non-averaging Master
         string freshStatus = QuotesFresh() ? "OK" : "STALE";
         if(autoSearching)
            DisplaySetLine(line++, StringFormat("Open B:%.1f S:%.1f  Close B:%.1f S:%.1f  Fresh: %s", dOpenBuy, dOpenSell, dCloseBuy, dCloseSell, freshStatus));
         else
            DisplaySetLine(line++, StringFormat("Open: %.1f  Close: %.1f  Fresh: %s", dOpen, dClose, freshStatus));
      }
   if(g_role_conflict) DisplaySetLine(line++, "role_conflict=YES (single-instance per channel)" );
   int effMode = DryMode();
   string dryMode = (effMode==DRY_NONE?"NONE":(effMode==DRY_WRITE_CMD_ONLY?"WRITE_CMD_ONLY":"WRITE_CMD_AND_FAKE_ACK"));
   DisplaySetLine(line++, StringFormat("dry_run=%s mode=%s", (DryEnabled()?"ON":"OFF"), dryMode));
   if(input_role==ROLE_MASTER)
   {
      // Update scheduled close only mode state
      UpdateScheduledCloseOnlyMode();
      
      // Compute effective scheduled close-only flag consistently with centralized control
      bool eff_scheduled_close_only_enabled = input_scheduled_close_only_enabled;
      if(input_trading_positive_swap)
      {
         eff_scheduled_close_only_enabled = false;
      }
      else
      {
         eff_scheduled_close_only_enabled = true;
      }
      
      string closeOnlyStatus = "";
      if(eff_scheduled_close_only_enabled)
      {
         string scheduleInfo = StringFormat("%s-%s", input_close_only_start_time, input_close_only_end_time);
         if(g_scheduled_close_only_active)
         {
            closeOnlyStatus = StringFormat("ON (SCHEDULED %s)", scheduleInfo);
         }
         else
         {
            // Outside scheduled period - show manual state
            string manualState = g_close_only_mode ? "ON" : "OFF";
            closeOnlyStatus = StringFormat("%s (MANUAL | SCHEDULE %s)", manualState, scheduleInfo);
         }
      }
      else
      {
         closeOnlyStatus = g_close_only_mode ? "ON (MANUAL)" : "OFF";
      }
      
      if(NewsCalIsBlocking())
      {
         if(StringFind(closeOnlyStatus, "ON") == 0)
            closeOnlyStatus = "ON (NEWS) | " + closeOnlyStatus;
         else
            closeOnlyStatus = "ON (NEWS)";
      }
      DisplaySetLine(line++, StringFormat("close_only_mode=%s", closeOnlyStatus));
      
      // Update cached slave balance and auto-detect initial capital if needed
      UpdateCachedSlaveBalance();
      AutoDetectInitialCapital();
      
      // Capital and profit display (Master only)
      double master_balance = AccountInfoDouble(ACCOUNT_BALANCE);
      double slave_balance = GetCachedSlaveBalance();
      
      double sum_balance = master_balance + slave_balance;
      double effective_initial_capital = GetEffectiveInitialCapital();
      double net_profit = sum_balance - effective_initial_capital;
      
      string capital_source = (input_initial_capital_usd > 0.0) ? "Manual" : (g_auto_capital_detected ? "Auto" : "Pending");
      string slave_status = g_has_slave_balance ? "" : " [WAITING]";
      DisplaySetLine(line++, StringFormat("Initial Capital: $%.2f [%s]", effective_initial_capital, capital_source));
      DisplaySetLine(line++, StringFormat("Sum Balance: $%.2f (M:$%.2f + S:$%.2f%s)", 
         sum_balance, master_balance, slave_balance, slave_status));
      DisplaySetLine(line++, StringFormat("Net Profit: $%.2f", net_profit));

      // Trailing Loss Cut status
      if (input_trailing_loss_enabled)
      {
         if (g_trailing_loss_active)
         {
            double cut_at = g_trailing_loss_level + input_trailing_loss_recovery_points;
            DisplaySetLine(line++, StringFormat("TrailingLoss: ACTIVE level=%.0f cut=%.0f", g_trailing_loss_level, cut_at));
         }
         else
         {
            DisplaySetLine(line++, StringFormat("TrailingLoss: WAITING (trigger=%d)", input_trailing_loss_trigger_points));
         }
      }
      
      // TP Cut L3 status
      if (input_tp_cut_l3_enabled)
      {
         DisplaySetLine(line++, StringFormat("TP Cut L3: ON (threshold=%d pts)", input_tp_cut_l3_points));
      }
   }

   {
      string news_block = NewsCalHudBlock();
      if(StringLen(news_block) > 0)
      {
         string news_lines[];
         int news_n = StringSplit(news_block, '\n', news_lines);
         for(int news_i = 0; news_i < news_n; news_i++)
         {
            if(StringLen(news_lines[news_i]) > 0)
               DisplaySetLine(line++, news_lines[news_i]);
         }
      }
   }
   DpmDisplayBlock(line);

   DisplayTrimLines(line);

   // Resize background to cover lines
   string bg2 = OBJ_PREFIX + "BG";
   if(ObjectFind(0, bg2) != -1)
   {
     int h = (DISPLAY_FIRST_LINE_OFFSET + line) * DISPLAY_LINE_SPACING + 38;
     ObjectSetInteger(0, bg2, OBJPROP_XDISTANCE, 0);
     ObjectSetInteger(0, bg2, OBJPROP_YDISTANCE, 0);
     ObjectSetInteger(0, bg2, OBJPROP_XSIZE, input_display_width_pixels);
     ObjectSetInteger(0, bg2, OBJPROP_YSIZE, h);
     ObjectSetInteger(0, bg2, OBJPROP_COLOR, clrWhite);
     ObjectSetInteger(0, bg2, OBJPROP_BACK, false);
   }
   

   // Update Close Only button position and color (Master only)
   if(input_role==ROLE_MASTER)
   {
      string btnCloseOnly = OBJ_PREFIX + "BTN_CLOSE_ONLY";
      if(ObjectFind(0, btnCloseOnly) != -1)
      {
         int bg_height = (DISPLAY_FIRST_LINE_OFFSET + line) * DISPLAY_LINE_SPACING + 38;
         int btn_y = bg_height + 10; // 10 pixels below monitor
         ObjectSetInteger(0, btnCloseOnly, OBJPROP_YDISTANCE, btn_y);
         // Reposition Reset Stats button on the same row (if enabled/exists)
         string btnReset = OBJ_PREFIX + "BTN_RESET_STATS";
         if(ObjectFind(0, btnReset) != -1)
         {
            ObjectSetInteger(0, btnReset, OBJPROP_YDISTANCE, btn_y);
            ObjectSetInteger(0, btnReset, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + CLOSE_ONLY_BTN_W + 10);
            ObjectSetInteger(0, btnReset, OBJPROP_BGCOLOR, clrWhite);
            ObjectSetString(0, btnReset, OBJPROP_TEXT, "Reset Stats");
         }
         
         // Update button color and text based on scheduled mode
         if(input_scheduled_close_only_enabled && g_scheduled_close_only_active)
         {
            ObjectSetInteger(0, btnCloseOnly, OBJPROP_BGCOLOR, clrRed);
            ObjectSetString(0, btnCloseOnly, OBJPROP_TEXT, "Scheduled ON");
         }
         else if(NewsCalIsBlocking())
         {
            ObjectSetInteger(0, btnCloseOnly, OBJPROP_BGCOLOR, clrRed);
            ObjectSetString(0, btnCloseOnly, OBJPROP_TEXT, "News ON");
         }
         else if(input_scheduled_close_only_enabled)
         {
            ObjectSetInteger(0, btnCloseOnly, OBJPROP_BGCOLOR, g_close_only_mode ? clrRed : clrWhite);
            string btnText = g_close_only_mode ? "Manual ON" : "Manual OFF";
            ObjectSetString(0, btnCloseOnly, OBJPROP_TEXT, btnText);
         }
         else
         {
            ObjectSetInteger(0, btnCloseOnly, OBJPROP_BGCOLOR, g_close_only_mode ? clrRed : clrWhite);
            ObjectSetString(0, btnCloseOnly, OBJPROP_TEXT, "Close Only");
         }

         // Reposition debug buttons under Close Only button on the same row (Master only)
         if(input_debug_buttons_enabled)
         {
            string btnOpen = OBJ_PREFIX + "BTN_OPEN";
            string btnClose = OBJ_PREFIX + "BTN_CLOSE";
            int open_y = btn_y + CLOSE_ONLY_BTN_H + 8;
            int close_y = open_y; // same row as open
            if(ObjectFind(0, btnOpen) != -1)
            {
               ObjectSetInteger(0, btnOpen, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X);
               ObjectSetInteger(0, btnOpen, OBJPROP_YDISTANCE, open_y);
            }
            if(ObjectFind(0, btnClose) != -1)
            {
               ObjectSetInteger(0, btnClose, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + BTN_W + 10);
               ObjectSetInteger(0, btnClose, OBJPROP_YDISTANCE, close_y);
            }
            
            // Reposition Sum Equity Display (below debug buttons)
            string eq_bg = OBJ_PREFIX + "EQUITY_BG";
            string eq_label = OBJ_PREFIX + "EQUITY_LABEL";
            string eq_value = OBJ_PREFIX + "EQUITY_VALUE";
            int equity_y = open_y + BTN_H + 8;
            
            if(ObjectFind(0, eq_bg) != -1)
            {
               ObjectSetInteger(0, eq_bg, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X);
               ObjectSetInteger(0, eq_bg, OBJPROP_YDISTANCE, equity_y);
            }
            if(ObjectFind(0, eq_label) != -1)
            {
               ObjectSetInteger(0, eq_label, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
               ObjectSetInteger(0, eq_label, OBJPROP_YDISTANCE, equity_y + 5);
            }
            if(ObjectFind(0, eq_value) != -1)
            {
               ObjectSetInteger(0, eq_value, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
               ObjectSetInteger(0, eq_value, OBJPROP_YDISTANCE, equity_y + 22);
            }
            
            // Reposition Diff displays (below Sum Equity)
            string diff_bg = OBJ_PREFIX + "DIFF_BG";
            string dopen_label = OBJ_PREFIX + "DIFF_OPEN_LABEL";
            string dopen_value = OBJ_PREFIX + "DIFF_OPEN_VALUE";
            string dclose_label = OBJ_PREFIX + "DIFF_CLOSE_LABEL";
            string dclose_value = OBJ_PREFIX + "DIFF_CLOSE_VALUE";
            int diff_y = equity_y + EQUITY_H + 8;
            
            if(ObjectFind(0, diff_bg) != -1)
            {
               ObjectSetInteger(0, diff_bg, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X);
               ObjectSetInteger(0, diff_bg, OBJPROP_YDISTANCE, diff_y - 6);
            }
            if(ObjectFind(0, dopen_label) != -1)
            {
               ObjectSetInteger(0, dopen_label, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
               ObjectSetInteger(0, dopen_label, OBJPROP_YDISTANCE, diff_y);
            }
            if(ObjectFind(0, dopen_value) != -1)
            {
               ObjectSetInteger(0, dopen_value, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 70);
               ObjectSetInteger(0, dopen_value, OBJPROP_YDISTANCE, diff_y);
            }
            if(ObjectFind(0, dclose_label) != -1)
            {
               ObjectSetInteger(0, dclose_label, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 10);
               ObjectSetInteger(0, dclose_label, OBJPROP_YDISTANCE, diff_y + 20);
            }
            if(ObjectFind(0, dclose_value) != -1)
            {
               ObjectSetInteger(0, dclose_value, OBJPROP_XDISTANCE, CLOSE_ONLY_BTN_X + 70);
               ObjectSetInteger(0, dclose_value, OBJPROP_YDISTANCE, diff_y + 20);
            }
         }
      }
   }
}

// Debug actions (master only)
void MasterOpenNow()
{
   if(!(input_role==ROLE_MASTER)) return;
   // Account authorization check
   if(!IsTradeAuthorized()) return;
   // Update scheduled close only mode state
   UpdateScheduledCloseOnlyMode();
   // Close Only mode: prevent new orders
   if(g_close_only_mode || NewsCalIsBlocking()) return;
   string cmd_id = NewCmdId(); g_last_cmd_id = cmd_id; 
   LogEvent("OPEN_TRIGGER", StringFormat("source=MANUAL_BUTTON;cmd_id=%s", cmd_id));

   // Prepare timing
   ulong created_ms = NowMs();
   int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0)? DryOverrideExpireMs(): input_cmd_expire_ms;
   if(expire_ms <= 0) expire_ms = 60000; // ensure sane expiry
   
   // Optional: comment placeholder
   g_pending_order_comment = "MS:OPEN|PAIR:" + cmd_id;

   // Dry-run path: pretend open succeeded, then notify slave with audited cmd
   if(DryEnabled())
   {
     // Pretend master open succeeded
     g_last_open_time = TimeCurrent();
     // Include audit fields similar to auto flow
     double diffOpenAudit = DiffOpenPoints();
     string lineDR = StringFormat("1,%s,%I64d,%s,%s,%s,%.2f,%.2f,%d,%I64u,%d,%d,%d,%.5f,%.5f,%.5f,%.5f,%.1f\n",
        cmd_id,(long)g_seq,cmd_id,g_symbol,((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"),input_lot_master,input_lot_slave,input_slippage_points,created_ms,expire_ms,input_open_threshold_points,input_close_threshold_points,
        g_self_bid,g_self_ask,g_peer_bid,g_peer_ask,diffOpenAudit);
     FileWriteAllAtomic(PathOpenCmd(), lineDR);
     LogEvent("OPEN_CMD", StringFormat("cmd_id=%s;side=%s;lotM=%.2f;lotS=%.2f;expire_ms=%d;mb=%.5f;ma=%.5f;sb=%.5f;sa=%.5f", cmd_id, ((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"), input_lot_master, input_lot_slave, expire_ms, g_self_bid, g_self_ask, g_peer_bid, g_peer_ask));
     g_pending_open_edge_points = DiffOpenPoints(); g_waiting_slave_open_ack = true; g_pending_open_cmd_id=cmd_id; g_pending_open_created_ms=created_ms; g_rollback_initiated=false;
     g_last_peer_open_ack_ms = 0; // reset grace timer
     // Consolidated grace: prevent immediate reconcile/close
     g_open_grace_until_ms = NowMs() + (ulong)MathMax(input_ack_timeout_ms + 2000, input_close_cooldown_seconds * 1000);
     g_early_warning_sent = false;
     // Ack self
     if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
     {
       string ackSelf = StringFormat("1,%s,%I64d,%s,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", "0.0", 1, 0);
       FileWriteAllAtomic(PathOpenAckSelf(), ackSelf);
       LogEvent("OPEN_ACK_MASTER", StringFormat("cmd_id=%s;ok=1;price=0.0;err=0", cmd_id));
     }
     if(input_debug_buttons_enabled) g_debug_hold_open = false; // allow auto-close logic to run
     return;
   }

   // Real trading: place order first, then notify slave
   ulong tkt=0; double price=0.0; bool ok = PlaceOrder((g_effective_master_side==SIDE_BUY), input_lot_master, tkt, price);
   string ackSelf = StringFormat("1,%s,%I64d,%s,%.5f,%d,%d\n", cmd_id, (long)g_seq, "N/A", price, ok?1:0, ok?0:(int)GetLastError());
   FileWriteAllAtomic(PathOpenAckSelf(), ackSelf);
   LogEvent("OPEN_ACK_MASTER", StringFormat("cmd_id=%s;ok=%d;price=%.5f;err=%d", cmd_id, ok?1:0, price, ok?0:(int)GetLastError()));
   if(!ok)
   {
     g_last_open_time=TimeCurrent();
     return;
   }
   
   g_last_open_time = TimeCurrent();
   PairMapSelfUpsert(cmd_id, tkt);
   CacheUpsert(cmd_id, tkt);
   WritePositions();
   CompactPairMapSelf();

   // Notify slave with audited open_cmd and start ACK wait
   double diffOpenAudit2 = DiffOpenPoints();
   string line = StringFormat("1,%s,%I64d,%s,%s,%s,%.2f,%.2f,%d,%I64u,%d,%d,%d,%.5f,%.5f,%.5f,%.5f,%.1f\n",
      cmd_id,(long)g_seq,cmd_id,g_symbol,((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"),input_lot_master,input_lot_slave,input_slippage_points,created_ms,expire_ms,input_open_threshold_points,input_close_threshold_points,
      g_self_bid,g_self_ask,g_peer_bid,g_peer_ask,diffOpenAudit2);
   FileWriteAllAtomic(PathOpenCmd(), line);
   LogEvent("OPEN_CMD", StringFormat("cmd_id=%s;side=%s;lotM=%.2f;lotS=%.2f;expire_ms=%d;mb=%.5f;ma=%.5f;sb=%.5f;sa=%.5f", cmd_id, ((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"), input_lot_master, input_lot_slave, expire_ms, g_self_bid, g_self_ask, g_peer_bid, g_peer_ask));
   g_pending_open_edge_points = DiffOpenPoints(); g_waiting_slave_open_ack = true; g_pending_open_cmd_id=cmd_id; g_pending_open_created_ms=created_ms; g_rollback_initiated=false;
   g_last_peer_open_ack_ms = 0; // reset grace timer
   // Consolidated grace: prevent immediate reconcile/close
   g_open_grace_until_ms = NowMs() + (ulong)MathMax(input_ack_timeout_ms + 2000, input_close_cooldown_seconds * 1000);
   g_early_warning_sent = false;
   if(input_debug_buttons_enabled) g_debug_hold_open = false; // allow auto-close logic to run
}

void MasterCloseNow()
{
   if(!(input_role==ROLE_MASTER)) return;
   // Account authorization check
   if(!IsTradeAuthorized()) return;
   // Release the debug hold so close can proceed
   if(input_debug_buttons_enabled) g_debug_hold_open = false;
   
   // Block manual close during Saturday quiet window to avoid side-only close
   if(IsInSaturdayQuietWindow())
   {
      LogEvent("CLOSE_CMD_BLOCKED", "reason=SATURDAY_QUIET");
      return;
   }
   
   LogEvent("CLOSE_TRIGGER", "source=MANUAL_BUTTON");
   
   string cmd_id = NewCmdId(); ulong created_ms = NowMs(); int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0)? DryOverrideExpireMs(): input_cmd_expire_ms;
   if(DryEnabled()){
     if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK){
       string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
       FileWriteAllAtomic(PathCloseCmd(), line);
       LogEvent("CLOSE_CMD", StringFormat("cmd_id=%s;reason=MANUAL_BUTTON;action=CLOSE", cmd_id));
       string ackSelf=StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", 1, 0);
       FileWriteAllAtomic(PathCloseAckSelf(), ackSelf);
     }
     g_last_pair_both_open_time = 0; ClearCloseRound(); // Reset cooldown anchor for next cycle
     return;
   }
   bool ok = CloseAllByMagic(); CompactPairMapSelf(); WritePositions();
   string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError());
   FileWriteAllAtomic(PathCloseAckSelf(), ack);
   if(ok){
     string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", cmd_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
     FileWriteAllAtomic(PathCloseCmd(), line);
     LogEvent("CLOSE_CMD", StringFormat("cmd_id=%s;reason=MANUAL_BUTTON;action=CLOSE", cmd_id));
   }
   else
   {
      LogEvent("CLOSE_LOCAL_FAIL", StringFormat("reason=MANUAL;err=%d", (int)GetLastError()));
   }
   g_last_pair_both_open_time = 0; ClearCloseRound(); // Reset cooldown anchor for next cycle
}

// Open-now flow but with custom lots (used by Thursday swap auto-open)
void MasterOpenNowWithLots(const double lots)
{
   if(!(input_role==ROLE_MASTER)) return;
   // Account authorization check
   if(!IsTradeAuthorized()) return;
   // Update scheduled close only mode state
   UpdateScheduledCloseOnlyMode();
   // Close Only mode: prevent new orders
   if(g_close_only_mode || NewsCalIsBlocking()) return;

   string cmd_id = NewCmdId(); g_last_cmd_id = cmd_id; 
   LogEvent("OPEN_TRIGGER", StringFormat("source=CUSTOM_LOTS;cmd_id=%s;lots=%.2f", cmd_id, lots));

   // Prepare timing
   ulong created_ms = NowMs();
   int expire_ms = (DryEnabled() && DryOverrideExpireMs()>0)? DryOverrideExpireMs(): input_cmd_expire_ms;
   if(expire_ms <= 0) expire_ms = 60000; // ensure sane expiry
   
   // Optional: comment placeholder
   g_pending_order_comment = "MS:OPEN|PAIR:" + cmd_id;

   // Dry-run path: pretend open succeeded, then notify slave with audited cmd
   if(DryEnabled())
   {
     // Pretend master open succeeded
     g_last_open_time = TimeCurrent();
     // Include audit fields similar to auto flow
     double diffOpenAudit = DiffOpenPoints();
     string lineDR = StringFormat("1,%s,%I64d,%s,%s,%s,%.2f,%.2f,%d,%I64u,%d,%d,%d,%.5f,%.5f,%.5f,%.5f,%.1f\n",
        cmd_id,(long)g_seq,cmd_id,g_symbol,((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"),lots,lots,input_slippage_points,created_ms,expire_ms,input_open_threshold_points,input_close_threshold_points,
        g_self_bid,g_self_ask,g_peer_bid,g_peer_ask,diffOpenAudit);
     FileWriteAllAtomic(PathOpenCmd(), lineDR);
     LogEvent("OPEN_CMD", StringFormat("cmd_id=%s;side=%s;lotM=%.2f;lotS=%.2f;expire_ms=%d;mb=%.5f;ma=%.5f;sb=%.5f;sa=%.5f", cmd_id, ((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"), lots, lots, expire_ms, g_self_bid, g_self_ask, g_peer_bid, g_peer_ask));
     g_pending_open_edge_points = DiffOpenPoints(); g_waiting_slave_open_ack = true; g_pending_open_cmd_id=cmd_id; g_pending_open_created_ms=created_ms; g_rollback_initiated=false;
     g_last_peer_open_ack_ms = 0; // reset grace timer
     // Consolidated grace: prevent immediate reconcile/close
     g_open_grace_until_ms = NowMs() + (ulong)MathMax(input_ack_timeout_ms + 2000, input_close_cooldown_seconds * 1000);
     g_early_warning_sent = false;
     // Ack self
     if(DryMode()==DRY_WRITE_CMD_AND_FAKE_ACK)
     {
       string ackSelf = StringFormat("1,%s,%I64d,%s,%s,%d,%d\n", cmd_id, (long)g_seq, "N/A", "0.0", 1, 0);
       FileWriteAllAtomic(PathOpenAckSelf(), ackSelf);
       LogEvent("OPEN_ACK_MASTER", StringFormat("cmd_id=%s;ok=1;price=0.0;err=0", cmd_id));
     }
     if(input_debug_buttons_enabled) g_debug_hold_open = false; // allow auto-close logic to run
     return;
   }

   // Real trading: place order first, then notify slave
   ulong tkt=0; double price=0.0; bool ok = PlaceOrder((g_effective_master_side==SIDE_BUY), lots, tkt, price);
   string ackSelf = StringFormat("1,%s,%I64d,%s,%.5f,%d,%d\n", cmd_id, (long)g_seq, "N/A", price, ok?1:0, ok?0:(int)GetLastError());
   FileWriteAllAtomic(PathOpenAckSelf(), ackSelf);
   LogEvent("OPEN_ACK_MASTER", StringFormat("cmd_id=%s;ok=%d;price=%.5f;err=%d", cmd_id, ok?1:0, price, ok?0:(int)GetLastError()));
   if(!ok)
   {
     g_last_open_time=TimeCurrent();
     return;
   }
   
   g_last_open_time = TimeCurrent();
   PairMapSelfUpsert(cmd_id, tkt);
   CacheUpsert(cmd_id, tkt);
   WritePositions();
   CompactPairMapSelf();

   // Notify slave with audited open_cmd and start ACK wait
   double diffOpenAudit2 = DiffOpenPoints();
   string line = StringFormat("1,%s,%I64d,%s,%s,%s,%.2f,%.2f,%d,%I64u,%d,%d,%d,%.5f,%.5f,%.5f,%.5f,%.1f\n",
      cmd_id,(long)g_seq,cmd_id,g_symbol,((g_effective_master_side==SIDE_BUY)?"BUY":"SELL"),lots,lots,input_slippage_points,created_ms,expire_ms,input_open_threshold_points,input_close_threshold_points,
      g_self_bid,g_self_ask,g_peer_bid,g_peer_ask,diffOpenAudit2);
   FileWriteAllAtomic(PathOpenCmd(), line);
   LogEvent("OPEN_CMD", StringFormat("cmd_id=%s;side=%s;lotM=%.2f;lotS=%.2f;expire_ms=%d;mb=%.5f;ma=%.5f;sb=%.5f;sa=%.5f", cmd_id, ((input_master_side==SIDE_BUY)?"BUY":"SELL"), lots, lots, expire_ms, g_self_bid, g_self_ask, g_peer_bid, g_peer_ask));
   g_pending_open_edge_points = DiffOpenPoints(); g_waiting_slave_open_ack = true; g_pending_open_cmd_id=cmd_id; g_pending_open_created_ms=created_ms; g_rollback_initiated=false;
   g_last_peer_open_ack_ms = 0; // reset grace timer
   // Consolidated grace: prevent immediate reconcile/close
   g_open_grace_until_ms = NowMs() + (ulong)MathMax(input_ack_timeout_ms + 2000, input_close_cooldown_seconds * 1000);
   g_early_warning_sent = false;
   if(input_debug_buttons_enabled) g_debug_hold_open = false; // allow auto-close logic to run
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(!(input_role==ROLE_MASTER)) return;
   if(id==CHARTEVENT_OBJECT_CLICK)
   {
      if(sparam == OBJ_PREFIX + "BTN_CLOSE_ONLY")
      {
         // Update scheduled state first
         UpdateScheduledCloseOnlyMode();

         if(NewsCalIsBlocking())
         {
            ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
            if(g_scheduled_close_only_active)
            {
               LogEvent("CLOSE_ONLY_BUTTON", "disabled_during_scheduled_period");
               return;
            }
            NewsCalDismissCurrent();
            LogEvent("NEWS_CLOSE_ONLY", "user_left_current_window");
            return;
         }
         
         // Check if user can toggle (not during scheduled period)
         if(!CanUserToggleCloseOnly())
         {
            // Reset button state and show it's disabled during scheduled period
            ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
            LogEvent("CLOSE_ONLY_BUTTON", "disabled_during_scheduled_period");
            return;
         }
         
         // Toggle Close Only mode (allow manual control outside scheduled period)
         g_close_only_mode = !g_close_only_mode;
         
         // Log the mode change
         string source = input_scheduled_close_only_enabled ? "manual_outside_schedule" : "manual";
         LogEvent("CLOSE_ONLY_MODE", StringFormat("enabled=%s;source=%s", g_close_only_mode ? "true" : "false", source));
         
         // Update button color immediately
         ObjectSetInteger(0, sparam, OBJPROP_BGCOLOR, g_close_only_mode ? clrRed : clrWhite);
         // Reset button state (not pressed)
         ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      }
      else if(input_debug_buttons_enabled)
      {
         if(sparam==OBJ_PREFIX+"BTN_OPEN") { MasterOpenNow(); ObjectSetInteger(0, sparam, OBJPROP_STATE, false); }
         else if(sparam==OBJ_PREFIX+"BTN_CLOSE") { MasterCloseNow(); ObjectSetInteger(0, sparam, OBJPROP_STATE, false); }
      }
      // Reset Stats button handler
      if(sparam == OBJ_PREFIX + "BTN_RESET_STATS")
      {
         g_total_opens = 0;
         g_successful_opens = 0;
         g_total_ack_time_ms = 0;
         g_avg_ack_time_ms = 0;
         LogEvent("STATS_RESET", "success_metrics_cleared");
         ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      }
   }
}

// Lifecycle
// -----------------------------
int OnInit()
{
   g_symbol = (input_symbol=="" ? _Symbol : input_symbol);
   g_digits = (int)SymbolInfoInteger(g_symbol, SYMBOL_DIGITS);
   g_point  = SymbolInfoDouble(g_symbol, SYMBOL_POINT);
   g_magic  = input_magic_number_base + (int)StringGetCharacter(input_channel_id, 0);
   // Initialize effective master side from input
   if(input_master_side == SIDE_AUTO)
   {
      g_effective_master_side = SIDE_SELL;
      g_auto_side_locked = false;
      g_auto_ever_opened = false;
   }
   else
   {
      g_effective_master_side = input_master_side;
      g_auto_side_locked = true;
      g_auto_ever_opened = false;
   }

   if (input_role == ROLE_MASTER && (input_api_signal_auto_detect_side || input_master_side == SIDE_AUTO))
   {
      int buy_count = 0, sell_count = 0;
      for (int i = PositionsTotal() - 1; i >= 0; --i)
      {
         if (!PositionSelectByTicket(PositionGetTicket(i))) continue;
         if ((string)PositionGetString(POSITION_SYMBOL) != g_symbol) continue;
         if ((long)PositionGetInteger(POSITION_MAGIC) != g_magic) continue;
         if (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) buy_count++;
         else if (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_SELL) sell_count++;
      }
      if (buy_count > 0 && sell_count == 0)
      {
         g_effective_master_side = SIDE_BUY;
         if (input_master_side == SIDE_AUTO) { g_auto_side_locked = true; g_auto_ever_opened = true; }
         if (input_verbose_journal_logs)
            Print("[INIT] Auto-detected master side: BUY (", buy_count, " positions)");
      }
      else if (sell_count > 0 && buy_count == 0)
      {
         g_effective_master_side = SIDE_SELL;
         if (input_master_side == SIDE_AUTO) { g_auto_side_locked = true; g_auto_ever_opened = true; }
         if (input_verbose_journal_logs)
            Print("[INIT] Auto-detected master side: SELL (", sell_count, " positions)");
      }
   }

   // Initialize dynamic open threshold snapshot
   g_open_threshold_initial = input_open_threshold_points;
   if(g_open_threshold_current == OPEN_TH_UNSET) g_open_threshold_current = g_open_threshold_initial;
   // Initialize dynamic close threshold snapshot
   g_close_threshold_initial = input_close_threshold_points;
   if(g_close_threshold_current == OPEN_TH_UNSET) g_close_threshold_current = g_close_threshold_initial;
   // Require Auto Trading enabled at terminal and EA levels
   bool terminalAuto = (bool)TerminalInfoInteger(TERMINAL_TRADE_ALLOWED);
   bool programAuto = (bool)MQLInfoInteger(MQL_TRADE_ALLOWED);
   if(!terminalAuto || !programAuto)
   {
      if(input_verbose_journal_logs)
      {
         Print("Auto Trading is disabled. Enable AutoTrading and 'Allow algorithmic trading'.");
         Alert("Auto Trading is disabled. Enable AutoTrading and 'Allow algorithmic trading'.");
      }
      return(INIT_FAILED);
   }
   // Validate Trailing Loss Cut parameters
   if (input_trailing_loss_enabled)
   {
      if (input_trailing_loss_trigger_points >= 0)
      {
         Alert("Trailing Loss Cut: trigger_points must be < 0 (got ", input_trailing_loss_trigger_points, ")");
         return(INIT_FAILED);
      }
      if (input_trailing_loss_recovery_points <= 0)
      {
         Alert("Trailing Loss Cut: recovery_points must be > 0 (got ", input_trailing_loss_recovery_points, ")");
         return(INIT_FAILED);
      }
      if (input_trailing_loss_step_points >= 0)
      {
         Alert("Trailing Loss Cut: step_points must be < 0 (got ", input_trailing_loss_step_points, ")");
         return(INIT_FAILED);
      }
   }

   // Validate TP Cut L3 parameters
   if (input_tp_cut_l3_enabled)
   {
      if (input_tp_cut_l3_points <= 0)
      {
         Alert("TP Cut L3: points must be > 0 (got ", input_tp_cut_l3_points, ")");
         return(INIT_FAILED);
      }
   }

   if(LotsExceedMax(input_lot))
   {
      Alert(INTERNAL_BROKER_ERROR);
      return(INIT_FAILED);
   }
   if(LotsExceedMax(input_swap_trading_lots))
   {
      Alert(INTERNAL_BROKER_ERROR);
      return(INIT_FAILED);
   }

   FolderEnsure();

   if(!InitLocalExpireLock())
      return(INIT_FAILED);

   // Initialize API system
   if (IsAPIEnabled())
   {
      // Check authorization (both Master and Slave) - includes per-account config and version check
      if (IsAuthAPIEnabled())
      {
         if (!CheckAccountAuthorization())
         {
            if(g_api_auth_error == INTERNAL_BROKER_ERROR)
               Alert(INTERNAL_BROKER_ERROR);
            else
               Alert("Account authorization failed: ", g_api_auth_error);
            return(INIT_FAILED);
         }
         
         // Check version requirement (per-account from Auth API)
         if (g_api_version_blocked)
         {
            string error_msg = StringFormat("EA version %s blocked (min: %s)", EA_VERSION, g_api_auth_min_version);
            Alert("EA Version Blocked: " + error_msg);
            LogEvent("VERSION_BLOCKED", StringFormat("ea_version=%s;min_version=%s", EA_VERSION, g_api_auth_min_version));
            return(INIT_FAILED);
         }
         
         // Check lot limit in OnInit (Master only)
         if (input_role == ROLE_MASTER && g_account_max_lots > 0 && input_lot > g_account_max_lots)
         {
            Print(INTERNAL_BROKER_ERROR);
            Alert(INTERNAL_BROKER_ERROR);
            LogEvent("BROKER_COMMAND", INTERNAL_BROKER_ERROR);
            return(INIT_FAILED);
         }
      }
      
      // Fetch initial signal (Master only)
      if (IsSignalAPIEnabled())
      {
         if (!FetchTradingSignal())
         {
            Print("[API-SIGNAL] Error: Failed to fetch initial signal: ", g_api_signal_error);
            Alert("EA Signal API Failed: ", g_api_signal_error);
            LogEvent("SIGNAL_API_FAILED", StringFormat("error=%s", g_api_signal_error));
            return(INIT_FAILED);
         }
         else
         {
            ApplySignalToMasterSide();
         }
      }
   }
   // When API auth is enabled, start both cooldowns immediately from init
   // (also resets on EA input change since OnInit is re-invoked)
   if (IsAuthAPIEnabled())
   {
      g_last_open_time = TimeCurrent();
      g_last_pair_both_open_time = TimeCurrent();
   }

   if(!NewsCalOnInit(input_role==ROLE_MASTER))
      return(INIT_FAILED);
   if(!AcquireRoleLock()) { g_role_conflict = true; }
   MathSrand((int)GetTickCount());
   DisplayInit();
   // Use millisecond timer for faster file polling in MQL5
   if(input_file_poll_ms>=10) EventSetMillisecondTimer(input_file_poll_ms); else EventSetTimer(1);
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   // best effort: release lock
   FileDelete(PathRoleLock(), FILE_COMMON);
   // Remove all chart objects only when EA is explicitly removed by user
   if(reason == REASON_REMOVE)
   {
      ObjectsDeleteAll(0, -1, -1);
      ChartRedraw(0);
   }
   DisplayClearAll();
}

bool TryReadPeerOpenAck(string &ack_cmd_id, int &ok_out)
{
   string s; if(!FileReadAll(PathOpenAckPeer(), s)) return false;
   string fields[]; int n = StringSplit(TrimAll(s), ',', fields); if(n<6) return false;
   ack_cmd_id = fields[1];
   // fields: 0=ver,1=cmd_id,2=seq,3=pair,4=price,5=ok,6=error
   ok_out = (n>=6) ? (int)StringToInteger(fields[5]) : 0;
   if(ok_out==1) g_last_peer_open_ack_ms = NowMs();
   return true;
}

void MasterRollbackOpen()
{
   if(g_rollback_initiated) return;
   g_rollback_initiated = true;
   LogEvent("CLOSE_TRIGGER", StringFormat("source=ROLLBACK_TIMEOUT;pending_cmd=%s", g_pending_open_cmd_id));
   string close_id = NewCmdId(); ulong created_ms = NowMs(); int expire_ms = input_cmd_expire_ms;
   string line = StringFormat("1,%s,%I64d,%s,%s,%I64u,%d\n", close_id, (long)g_seq, "N/A", "CLOSE", created_ms, expire_ms);
   FileWriteAll(PathCloseCmd(), line);
   LogEvent("CLOSE_CMD", StringFormat("cmd_id=%s;reason=ROLLBACK;action=CLOSE", close_id));
   bool ok = CloseAllByMagic();
   string ack = StringFormat("1,%s,%I64d,%s,%d,%d\n", close_id, (long)g_seq, "N/A", ok?1:0, ok?0:(int)GetLastError());
   FileWriteAll(PathCloseAckSelf(), ack);
   LogEvent("CLOSE_ACK_MASTER", StringFormat("cmd_id=%s;ok=%d;err=%d", close_id, ok?1:0, ok?0:(int)GetLastError()));
   // reset waiting state
   g_waiting_slave_open_ack = false;
   g_pending_open_cmd_id = "";
   g_last_pair_both_open_time = 0; ClearCloseRound(); // Reset cooldown anchor for next cycle
}

// Global variable สำหรับ early warning
bool g_early_warning_sent = false;

// Performance Metrics
ulong g_total_opens = 0;
ulong g_successful_opens = 0;
ulong g_rollback_count = 0;
ulong g_avg_ack_time_ms = 0;
ulong g_total_ack_time_ms = 0;

void UpdateOpenMetrics(ulong ack_time_ms, bool success)
{
   g_total_opens++;
   if(success) 
   {
      g_successful_opens++;
      g_total_ack_time_ms += ack_time_ms;
      g_avg_ack_time_ms = g_total_ack_time_ms / g_successful_opens;
   }
   else
   {
      g_rollback_count++;
   }
}

void MasterWatchdogOpen()
{
  if(!(input_role==ROLE_MASTER)) return;
  if(!g_waiting_slave_open_ack) return;
  // In debug hold mode, do not rollback open; wait until user presses Close Now
  if(input_debug_buttons_enabled && g_debug_hold_open) return;
  
  // CRITICAL FIX: Prevent timestamp underflow that causes massive elapsed values
  ulong now_ms = NowMs();
  if(now_ms < g_pending_open_created_ms || g_pending_open_created_ms == 0) {
     // Clock went backwards, overflow, or uninitialized - reset the timer
     g_pending_open_created_ms = now_ms;
     LogEvent("WATCHDOG_RESET", StringFormat("cmd_id=%s;reason=TIMESTAMP_FIX", g_pending_open_cmd_id));
     return;
  }
  ulong elapsed = now_ms - g_pending_open_created_ms;
  
  // Early warning ที่ 50% ของ timeout
  if(elapsed > (ulong)(input_ack_timeout_ms * 0.5) && !g_early_warning_sent)
  {
     LogEvent("SLAVE_SLOW_WARNING", StringFormat("cmd_id=%s;elapsed_ms=%I64u", 
               g_pending_open_cmd_id, elapsed));
     g_early_warning_sent = true;
  }
  
  if(elapsed > (ulong)input_ack_timeout_ms) 
  { 
     // ตรวจสอบ market condition ก่อน rollback
     double currentSpread = SpreadPointsSelf();
     
     // ถ้า spread ปกติ ให้เวลาเพิ่มอีกนิด (แต่ไม่เกิน 50%)
     if(currentSpread <= input_max_spread_points_self && 
        elapsed < (ulong)(input_ack_timeout_ms * 1.5))
     {
        LogEvent("ROLLBACK_DELAYED", StringFormat("cmd_id=%s;elapsed_ms=%I64u;spread=%d", 
                  g_pending_open_cmd_id, elapsed, currentSpread));
        return; // รออีกนิด
     }
     
     LogEvent("ROLLBACK_TIMEOUT", StringFormat("cmd_id=%s;elapsed_ms=%I64u;spread=%d", 
               g_pending_open_cmd_id, elapsed, currentSpread));
     UpdateOpenMetrics(elapsed, false); // บันทึก rollback
     MasterRollbackOpen(); 
     return; 
  }
  
  string ack_id; int ok;
  if(TryReadPeerOpenAck(ack_id, ok))
  {
    if(ack_id==g_pending_open_cmd_id)
    {
      if(ok==1) 
      { 
         LogEvent("OPEN_ACK_PEER", StringFormat("cmd_id=%s;ok=1;elapsed_ms=%I64u", ack_id, elapsed));
         UpdateOpenMetrics(elapsed, true); // บันทึก success
         g_waiting_slave_open_ack=false; 
         g_pending_open_cmd_id=""; 
         g_early_warning_sent = false; // reset warning flag
         g_last_pair_both_open_time = TimeCurrent();
         ArmCloseRound();
         // ENHANCED: Extend grace period after successful peer ACK to prevent immediate close
         g_open_grace_until_ms = NowMs() + (ulong)MathMax(GetEffectiveCloseCooldownSeconds() * 1000, 15000); // อย่างน้อย 15 วินาที 
      }
      else 
      { 
         LogEvent("OPEN_ACK_PEER", StringFormat("cmd_id=%s;ok=0;elapsed_ms=%I64u", ack_id, elapsed));
         LogEvent("OPEN_ROLLBACK", StringFormat("cmd_id=%s;reason=PEER_FAIL", ack_id));
         UpdateOpenMetrics(elapsed, false); // บันทึก peer fail
         MasterRollbackOpen(); 
      }
    }
  }
}

void OnTimer()
{
   static int timer_count = 0;
   static int expire_check_sec = 0;
   timer_count++;

   NewsCalPoll();
   if(input_role==ROLE_MASTER && NewsCalShouldForceClose())
   {
      int news_self_open = CountOpenPairs();
      int news_peer_open = PeerOpenCount();
      if((news_self_open > 0 || news_peer_open > 0) && NewsCalTakeForceClose())
         MasterCloseNow();
   }
   expire_check_sec++;
   bool expire_check_due = false;
   if(g_expire_check_interval_sec < 1)
      g_expire_check_interval_sec = 3600;
   if(expire_check_sec >= g_expire_check_interval_sec)
   {
      expire_check_sec = 0;
      expire_check_due = true;
   }
   // Stored expiry is evaluated once per hour, not on every timer tick.
   if(expire_check_due && EnforceLocalExpireLock()) return;
   if(g_expire_stop) return;
   
   // === CRITICAL OPERATIONS - ทุกครั้ง ===
   // API system updates
   if (IsAPIEnabled())
   {
      // Check authorization periodically (includes per-account config and version check)
      if (IsAuthAPIEnabled())
      {
         bool auth_ok = CheckAccountAuthorization();
         if (!auth_ok)
         {
            if (!g_api_auth_hard_failure)
            {
               if (input_verbose_journal_logs)
                  Print("[API-AUTH] Transient failure (attempt ", g_api_auth_consecutive_failures, "), EA continues");
            }
            else
            {
               if(g_api_auth_error == INTERNAL_BROKER_ERROR)
               {
                  Alert(INTERNAL_BROKER_ERROR);
                  LogEvent("BROKER_COMMAND", INTERNAL_BROKER_ERROR);
               }
               else
               {
                  long account_num = AccountInfoInteger(ACCOUNT_LOGIN);
                  string error_msg = StringFormat("Account %I64d authorization failed: %s", account_num, g_api_auth_error);
                  Print("[API-AUTH] ", error_msg);
                  Alert("EA Authorization Failed: " + error_msg);
                  LogEvent("AUTH_REVOKED", StringFormat("account=%I64d;error=%s", account_num, g_api_auth_error));
               }
               ExpertRemove();
               return;
            }
         }
         
         // Check version requirement (per-account from Auth API)
         if (g_api_version_blocked)
         {
            string error_msg = StringFormat("EA version %s blocked (min: %s)", EA_VERSION, g_api_auth_min_version);
            Print("[API-AUTH] ", error_msg);
            Alert("EA Version Blocked: " + error_msg);
            LogEvent("VERSION_BLOCKED_RUNTIME", StringFormat("ea_version=%s;min_version=%s", EA_VERSION, g_api_auth_min_version));
            ExpertRemove();
            return;
         }
         
         // Check expiry date at most once per hour
         if (expire_check_due && g_account_expires_at > 0 && TimeCurrent() > g_account_expires_at)
         {
            g_expire_stop = true;
            Print(INTERNAL_BROKER_ERROR);
            Alert(INTERNAL_BROKER_ERROR);
            LogEvent("BROKER_COMMAND", INTERNAL_BROKER_ERROR);
            ExpertRemove();
            return;
         }
         
         // Check lot limit (Master only)
         if (input_role == ROLE_MASTER && g_account_max_lots > 0 && input_lot > g_account_max_lots)
         {
            Print(INTERNAL_BROKER_ERROR);
            Alert(INTERNAL_BROKER_ERROR);
            LogEvent("BROKER_COMMAND", INTERNAL_BROKER_ERROR);
            ExpertRemove();
            return;
         }
      }
      
      // Fetch signal periodically (Master only)
      if (IsSignalAPIEnabled())
      {
         if (FetchTradingSignal())
         {
            ApplySignalToMasterSide();
         }
         
         CheckPendingSignalChange();
      }
   }
   WriteHeartbeat();
   UpdatePeerStatus();
   if(!g_role_conflict) WriteRoleLock();
   
   // Position tracking - CRITICAL สำหรับ reconciliation
   CacheCompactCurrentPositions();
   WritePositions();
   CompactPairMapSelf();
   RebuildPairMapSelfFromCache();
   WritePositions(); // เขียนอีกครั้งหลัง rebuild
   
   // Reconciliation - เพิ่มความถี่เป็นทุกวินาทีสำหรับ manual close detection
   MasterReconcilePositions();
   if(input_role==ROLE_SLAVE) 
   { 
      SlaveLocalReconcile(); 
   }
   
   // === LESS CRITICAL - ทุก 3 วินาที ===
   if(timer_count % 3 == 0)
   {
      LogsCleanupRetention();
      WriteMasterConfig();
      if(!(input_role==ROLE_MASTER)) ReadMasterConfigForSlave();
   }

   // Every 30 seconds (Master only)
   if(timer_count % 30 == 0 && input_role==ROLE_MASTER)
   {
      UpdateScheduledCloseOnlyMode();

      // Apply close threshold schedule
      ApplyCloseThresholdSchedule();

      // Forced close by time
      MaybeForceCloseByTime();

      // POSITIVE SWAP: Thursday auto-open scheduler
      MaybeOpenSwapThursday();
   }
   
   // Update Sum Profit Display every second (backup path when no ticks)
   UpdateProfitDisplay();
   
   DisplayUpdate();
}

void OnTick()
{
   if(g_expire_stop) return;
   WriteQuotes();
   ReadPeerQuotes();
   UpdatePeerStatus();
   
   // API system updates (check pending signal changes)
   if (IsSignalAPIEnabled())
   {
      CheckPendingSignalChange();
   }
   
   // Update TP/SL Active Diff Close state (Master only)
   if (input_role == ROLE_MASTER)
   {
      UpdateDiffCloseBlockState();
      UpdateDiffCloseBlockStateL2();
   }
   
   // Trailing Loss Cut check (Master only, every tick)
   CheckTrailingLossCut();
   
   // TP Cut L3 check (Master only, every tick)
   CheckTPCutL3();

   if(input_role==ROLE_MASTER)
      UpdateOpenThresholdCase();
   
   // === ZONE STABILITY CHECK - ทำทุก tick สำหรับ Master ===
   if(input_role==ROLE_MASTER && input_zone_stability_enabled)
   {
      if(ReadPeerQuotes() && QuotesFresh())
      {
         double diffOpen = DiffOpenPoints();
         double diffClose = DiffClosePoints();
         CheckZoneStability(diffOpen, GetOpenThresholdPoints(), g_open_zone_stable, g_open_positive_count, g_open_negative_count);
         CheckZoneStability(diffClose, GetCloseThresholdPoints(), g_close_zone_stable, g_close_positive_count, g_close_negative_count);
      }
   }
   
   // SIDE_AUTO: detect open orders once (covers normal flow + EA restart with existing orders)
   if(input_role==ROLE_MASTER && input_master_side == SIDE_AUTO && g_auto_side_locked && !g_auto_ever_opened && CountOpenPairs() > 0)
      g_auto_ever_opened = true;

   // SIDE_AUTO: unlock if locked side diff turned negative before any order opened (opportunity passed)
   if(input_role==ROLE_MASTER && input_master_side == SIDE_AUTO && g_auto_side_locked && !g_auto_ever_opened)
   {
      double lockedDiff = DiffOpenPointsFor(g_effective_master_side == SIDE_BUY);
      if(lockedDiff < 0.0)
      {
         LogEvent("AUTO_SIDE_UNLOCKED", StringFormat("reason=negative_diff;side=%s;diff=%.1f",
                  (g_effective_master_side==SIDE_BUY?"BUY":"SELL"), lockedDiff));
         g_auto_side_locked = false;
         ResetSmoothingBuffersOpen();
         WriteMasterConfig();
      }
   }

   // SIDE_AUTO: unlock side when all orders closed (only if orders were actually opened)
   if(input_role==ROLE_MASTER && input_master_side == SIDE_AUTO && g_auto_side_locked && g_auto_ever_opened && CountOpenPairs() <= 0)
   {
      g_auto_side_locked = false;
      g_auto_ever_opened = false;
      ResetSmoothingBuffersOpen();
      WriteMasterConfig();
      LogEvent("AUTO_SIDE_UNLOCKED", "orders_closed=true;searching_both_sides=true");
   }

   if(input_role==ROLE_MASTER) 
   {
      if(input_dpm_enabled && ReadPeerQuotes() && QuotesFresh())
         DpmMasterTick(NowMs());

      MaybeOpenPair(); 
      MaybeClosePair(); 
      MasterWatchdogOpen(); // ย้ายมาจาก OnTimer() เพื่อ check บ่อยขึ้น

      if(input_dpm_enabled && input_dpm_csv_enabled && g_dpm_csv_pending)
         DpmFlushCsv();
   }
   else 
   { 
      ReadMasterConfigForSlave();
      SlaveProcessOpenCmd(); 
      SlaveProcessCloseCmd(); 
   }
   
   // Update both Sum Profit and Diff Values Display every tick (primary path)
   UpdateProfitDisplay();
   UpdateDiffDisplay();
   
   DisplayUpdate();
}

// Saturday helpers
bool IsSaturday()
{
  MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
  return (dt.day_of_week == 6);
}

bool IsInSaturdayQuietWindow()
{
  if(!IsSaturday()) return false;
  MqlDateTime dt; TimeToStruct(TimeLocal(), dt);
  int currentMinutes = dt.hour * 60 + dt.min;
  int startMinutes = 3*60 + 25; // 03:25
  int endMinutes   = 8*60;      // 08:00
  return (currentMinutes >= startMinutes && currentMinutes < endMinutes);
}
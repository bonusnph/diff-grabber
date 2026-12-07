// Forex Factory high-impact calendar used to drive close-only.
// The HTML calendar page is behind a Cloudflare challenge, which WebRequest cannot pass.
// This module reads the weekly JSON feed that backs that calendar and converts event
// instants to a GMT+7 wall clock, which matches TimeLocal() on the machines running the EA.
//
// Integration:
//   NewsCalOnInit(master)-> false means return INIT_FAILED (WebRequest URL not allowed)
//                          Only the master fetches. Slave passes false and skips the allow-URL check.
//   NewsCalPoll()        -> call from OnTimer
//   NewsCalIsBlocking()    -> OR into the open guard; do not overwrite manual/schedule flags
//   NewsCalDismissCurrent()-> same close-only button leaves the current news window early
//   NewsCalShouldForceClose()-> true in the minutes before an event when force close is enabled
//   NewsCalTakeForceClose()-> same window, true at most once each 20 seconds
//   NewsCalHudBlock()      -> chart hub lines separated by '\n' (empty when the feature is off)

#define NEWS_CAL_URL       "https://nfs.faireconomy.media/ff_calendar_thisweek.json"
#define NEWS_CAL_ALLOW_URL "https://nfs.faireconomy.media"
#define NEWS_CAL_TZ_HOURS  7
#define NEWS_CAL_MAX       256
#define NEWS_CAL_RETRY_SEC 1800

input bool   input_news_close_only_enabled = true;   // News close-only: enable (false skips the URL check)
input string input_news_currencies         = "USD";  // News close-only: currencies, comma-separated (USD,EUR)
input string input_news_impacts            = "high"; // News close-only: impacts, comma-separated (high,medium,low)
input int    input_news_buffer_before_min  = 60;     // News close-only: minutes before the event
input int    input_news_buffer_after_min   = 60;     // News close-only: minutes after the event
input int    input_news_refresh_hours      = 12;     // News close-only: refetch every N hours (0 = init only)
input bool   input_news_force_close_enabled   = true; // News: force close open trades before the event
input int    input_news_force_close_before_min = 30;  // News: minutes before the event to force close

struct NewsCalItem
{
   datetime when_local;
   string   currency;
   string   title;
};

NewsCalItem g_news_items[NEWS_CAL_MAX];
NewsCalItem g_news_stage[NEWS_CAL_MAX];
int         g_news_count = 0;
bool        g_news_have_data = false;
bool        g_news_last_fetch_ok = false;
bool        g_news_using_cache = false;
bool        g_news_blocking = false;
bool        g_news_master = false;
bool        g_news_paused = false;
int         g_news_last_error = 0;
int         g_news_next_index = -1;
int         g_news_before_sec = 0;
int         g_news_after_sec = 0;
datetime    g_news_last_attempt = 0;
datetime    g_news_skip_until = 0;
bool        g_news_force_close = false;
int         g_news_force_sec = 0;
datetime    g_news_force_sent = 0;
string      g_news_ccy_key = "USD";
string      g_news_impact_key = "high";

long NewsDaysFromCivil(const int y_in, const int m, const int d)
{
   int y = y_in;
   if(m <= 2)
      y -= 1;
   int era = (y >= 0 ? y : y - 399) / 400;
   int yoe = y - era * 400;
   int doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
   int doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
   return (long)era * 146097 + doe - 719468;
}

void NewsCivilFromDays(const long z_in, int &y, int &m, int &d)
{
   long z = z_in + 719468;
   long era = (z >= 0 ? z : z - 146096) / 146097;
   long doe = z - era * 146097;
   long yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
   y = (int)(yoe + era * 400);
   int doy = (int)(doe - (365 * yoe + yoe / 4 - yoe / 100));
   int mp = (5 * doy + 2) / 153;
   d = doy - (153 * mp + 2) / 5 + 1;
   m = mp + (mp < 10 ? 3 : -9);
   if(m <= 2)
      y += 1;
}

bool NewsIsoToLocal(const string iso, datetime &local_dt)
{
   local_dt = 0;
   if(StringLen(iso) < 19)
      return false;
   if(StringGetCharacter(iso, 4) != '-' || StringGetCharacter(iso, 10) != 'T')
      return false;
   int y = (int)StringToInteger(StringSubstr(iso, 0, 4));
   int mo = (int)StringToInteger(StringSubstr(iso, 5, 2));
   int d = (int)StringToInteger(StringSubstr(iso, 8, 2));
   int hh = (int)StringToInteger(StringSubstr(iso, 11, 2));
   int mi = (int)StringToInteger(StringSubstr(iso, 14, 2));
   int ss = (int)StringToInteger(StringSubstr(iso, 17, 2));
   if(y < 2020 || mo < 1 || mo > 12 || d < 1 || d > 31)
      return false;
   int off = 0;
   if(StringLen(iso) >= 25 && (StringGetCharacter(iso, 19) == '+' || StringGetCharacter(iso, 19) == '-'))
   {
      int sign = (StringGetCharacter(iso, 19) == '-') ? -1 : 1;
      int oh = (int)StringToInteger(StringSubstr(iso, 20, 2));
      int om = (int)StringToInteger(StringSubstr(iso, 23, 2));
      off = sign * (oh * 3600 + om * 60);
   }
   long unix_utc = NewsDaysFromCivil(y, mo, d) * 86400 + hh * 3600 + mi * 60 + ss - off;
   long plus7 = unix_utc + (long)NEWS_CAL_TZ_HOURS * 3600;
   long days = plus7 / 86400;
   long tod = plus7 % 86400;
   if(tod < 0)
   {
      tod += 86400;
      days -= 1;
   }
   int yy, mm, dd;
   NewsCivilFromDays(days, yy, mm, dd);
   int HH = (int)(tod / 3600);
   int MM = (int)((tod % 3600) / 60);
   int SS = (int)(tod % 60);
   local_dt = StringToTime(StringFormat("%04d.%02d.%02d %02d:%02d:%02d", yy, mm, dd, HH, MM, SS));
   return (local_dt > 0);
}

void NewsNormList(const string raw, const bool as_currency, string &joined)
{
   string src = raw;
   StringReplace(src, ";", ",");
   StringReplace(src, "|", ",");
   StringReplace(src, " ", ",");
   if(as_currency)
      StringToUpper(src);
   else
      StringToLower(src);
   string parts[];
   int n = StringSplit(src, ',', parts);
   string kept[];
   ArrayResize(kept, 0);
   if(n < 0)
      n = 0;
   for(int i = 0; i < n; i++)
   {
      string token = parts[i];
      StringTrimLeft(token);
      StringTrimRight(token);
      if(StringLen(token) == 0)
         continue;
      if(as_currency)
      {
         if(StringLen(token) < 2 || StringLen(token) > 6)
            continue;
      }
      else if(token != "high" && token != "medium" && token != "low")
      {
         continue;
      }
      bool dup = false;
      int kc = ArraySize(kept);
      for(int j = 0; j < kc; j++)
      {
         if(kept[j] == token)
            dup = true;
      }
      if(dup)
         continue;
      ArrayResize(kept, kc + 1);
      kept[kc] = token;
   }
   int kc = ArraySize(kept);
   for(int a = 0; a < kc; a++)
   {
      for(int b = a + 1; b < kc; b++)
      {
         if(kept[b] < kept[a])
         {
            string tmp = kept[a];
            kept[a] = kept[b];
            kept[b] = tmp;
         }
      }
   }
   if(kc == 0)
   {
      joined = as_currency ? "USD" : "high";
      return;
   }
   joined = "";
   for(int i = 0; i < kc; i++)
   {
      if(i > 0)
         joined += ",";
      joined += kept[i];
   }
}

void NewsEnsureFilter()
{
   NewsNormList(input_news_currencies, true, g_news_ccy_key);
   NewsNormList(input_news_impacts, false, g_news_impact_key);
}

bool NewsListHas(const string list, const string token)
{
   return (StringFind("," + list + ",", "," + token + ",") >= 0);
}

string NewsCacheName()
{
   string name = "ff_news_" + g_news_ccy_key + "_" + g_news_impact_key + ".txt";
   StringReplace(name, ",", "-");
   return name;
}

string NewsClip(const string text, const int max_len)
{
   if(StringLen(text) <= max_len)
      return text;
   if(max_len <= 3)
      return StringSubstr(text, 0, max_len);
   return StringSubstr(text, 0, max_len - 3) + "...";
}

string NewsRemain(const int sec_in)
{
   int sec = sec_in;
   if(sec < 60)
      return "<1m";
   int days = sec / 86400;
   int hours = (sec % 86400) / 3600;
   int mins = (sec % 3600) / 60;
   if(days > 0)
      return StringFormat("%dd %dh %dm", days, hours, mins);
   if(hours > 0)
      return StringFormat("%dh %dm", hours, mins);
   return StringFormat("%dm", mins);
}

int NewsReadJsonString(const string src, const int quote_pos, string &out)
{
   out = "";
   int n = StringLen(src);
   if(quote_pos < 0 || quote_pos >= n || StringGetCharacter(src, quote_pos) != '"')
      return -1;
   for(int i = quote_pos + 1; i < n; i++)
   {
      ushort ch = (ushort)StringGetCharacter(src, i);
      if(ch == '\\')
      {
         i++;
         if(i >= n)
            return -1;
         ushort esc = (ushort)StringGetCharacter(src, i);
         if(esc == 'n' || esc == 'r' || esc == 't')
            out += " ";
         else
            out += ShortToString(esc);
         continue;
      }
      if(ch == '"')
         return i + 1;
      out += ShortToString(ch);
   }
   return -1;
}

bool NewsFindJsonString(const string json, const int from, const int until, const string key, string &value)
{
   value = "";
   string pattern = "\"" + key + "\"";
   int k = StringFind(json, pattern, from);
   if(k < 0 || (until > 0 && k >= until))
      return false;
   int colon = StringFind(json, ":", k + StringLen(pattern));
   if(colon < 0 || (until > 0 && colon >= until))
      return false;
   int q = colon + 1;
   int n = StringLen(json);
   while(q < n && StringGetCharacter(json, q) <= ' ')
      q++;
   if(q >= n || StringGetCharacter(json, q) != '"')
      return false;
   return (NewsReadJsonString(json, q, value) > 0);
}

bool NewsParseFeed(const string body, int &count)
{
   count = 0;
   string trimmed = body;
   StringTrimLeft(trimmed);
   StringTrimRight(trimmed);
   if(trimmed == "[]")
      return true;
   if(StringFind(body, "\"title\"") < 0 || StringFind(body, "\"impact\"") < 0)
      return false;
   NewsEnsureFilter();
   int p = 0;
   int guard = 0;
   while(guard < 400 && count < NEWS_CAL_MAX)
   {
      guard++;
      int title_key = StringFind(body, "\"title\"", p);
      if(title_key < 0)
         break;
      int next_title = StringFind(body, "\"title\"", title_key + 7);
      string title, country, date_s, impact;
      if(!NewsFindJsonString(body, title_key, next_title, "title", title))
      {
         p = title_key + 7;
         continue;
      }
      if(!NewsFindJsonString(body, title_key, next_title, "country", country))
      {
         p = title_key + 7;
         continue;
      }
      if(!NewsFindJsonString(body, title_key, next_title, "date", date_s))
      {
         p = title_key + 7;
         continue;
      }
      if(!NewsFindJsonString(body, title_key, next_title, "impact", impact))
      {
         p = title_key + 7;
         continue;
      }
      string impact_l = impact;
      StringToLower(impact_l);
      StringTrimLeft(impact_l);
      StringTrimRight(impact_l);
      string country_u = country;
      StringToUpper(country_u);
      StringTrimLeft(country_u);
      StringTrimRight(country_u);
      datetime when_local = 0;
      if(NewsListHas(g_news_impact_key, impact_l) &&
         NewsListHas(g_news_ccy_key, country_u) &&
         NewsIsoToLocal(date_s, when_local))
      {
         StringReplace(title, "|", "/");
         StringReplace(title, "\n", " ");
         StringReplace(title, "\r", " ");
         g_news_stage[count].when_local = when_local;
         g_news_stage[count].currency = country_u;
         g_news_stage[count].title = title;
         count++;
      }
      if(next_title < 0)
         break;
      p = next_title;
   }
   return true;
}

void NewsSortItems()
{
   for(int i = 1; i < g_news_count; i++)
   {
      datetime key_when = g_news_items[i].when_local;
      string key_ccy = g_news_items[i].currency;
      string key_title = g_news_items[i].title;
      int j = i - 1;
      while(j >= 0 && g_news_items[j].when_local > key_when)
      {
         g_news_items[j + 1].when_local = g_news_items[j].when_local;
         g_news_items[j + 1].currency = g_news_items[j].currency;
         g_news_items[j + 1].title = g_news_items[j].title;
         j--;
      }
      g_news_items[j + 1].when_local = key_when;
      g_news_items[j + 1].currency = key_ccy;
      g_news_items[j + 1].title = key_title;
   }
}

void NewsSaveCache()
{
   NewsEnsureFilter();
   int fh = FileOpen(NewsCacheName(), FILE_WRITE|FILE_TXT|FILE_COMMON);
   if(fh == INVALID_HANDLE)
      return;
   FileWrite(fh, "FFNEWS1");
   FileWrite(fh, g_news_ccy_key + "/" + g_news_impact_key);
   FileWrite(fh, IntegerToString((long)TimeLocal()));
   for(int i = 0; i < g_news_count; i++)
   {
      FileWrite(fh, IntegerToString((long)g_news_items[i].when_local) + "|" +
                     g_news_items[i].currency + "|" + g_news_items[i].title);
   }
   FileClose(fh);
}

bool NewsLoadCache()
{
   NewsEnsureFilter();
   int fh = FileOpen(NewsCacheName(), FILE_READ|FILE_TXT|FILE_COMMON);
   if(fh == INVALID_HANDLE)
      return false;
   string ver = FileReadString(fh);
   string filter = FileReadString(fh);
   string fetched = FileReadString(fh);
   if(ver != "FFNEWS1" || filter != (g_news_ccy_key + "/" + g_news_impact_key))
   {
      FileClose(fh);
      return false;
   }
   int count = 0;
   while(!FileIsEnding(fh) && count < NEWS_CAL_MAX)
   {
      string line = FileReadString(fh);
      if(StringLen(line) == 0)
         continue;
      int bar = StringFind(line, "|");
      int bar2 = (bar >= 0) ? StringFind(line, "|", bar + 1) : -1;
      if(bar <= 0 || bar2 <= bar)
         continue;
      datetime when_local = (datetime)StringToInteger(StringSubstr(line, 0, bar));
      if(when_local <= 0)
         continue;
      g_news_items[count].when_local = when_local;
      g_news_items[count].currency = StringSubstr(line, bar + 1, bar2 - bar - 1);
      g_news_items[count].title = StringSubstr(line, bar2 + 1);
      count++;
   }
   FileClose(fh);
   g_news_count = count;
   NewsSortItems();
   g_news_have_data = true;
   g_news_using_cache = true;
   if(StringLen(fetched) > 0)
      g_news_last_attempt = (datetime)StringToInteger(fetched);
   return true;
}

bool NewsHttpGet(const string url, string &body, int &http_code, int &err, bool &url_blocked)
{
   body = "";
   http_code = 0;
   err = 0;
   url_blocked = false;
   ResetLastError();
   string headers = "User-Agent: MetaTrader News Calendar/1.0\r\n";
   char data[], result[];
   string result_headers;
   int res = WebRequest("GET", url, headers, 8000, data, result, result_headers);
   if(res == -1)
   {
      err = GetLastError();
      url_blocked = (err == 4060 || err == 4014);
      return false;
   }
   http_code = res;
   if(res != 200)
   {
      err = res;
      return false;
   }
   body = CharArrayToString(result);
   return (StringLen(body) > 0);
}

bool NewsCalFetch(bool &url_blocked)
{
   url_blocked = false;
   NewsEnsureFilter();
   g_news_last_attempt = TimeLocal();
   string body;
   int http_code = 0;
   int err = 0;
   if(!NewsHttpGet(NEWS_CAL_URL, body, http_code, err, url_blocked))
   {
      g_news_last_fetch_ok = false;
      g_news_last_error = err;
      return false;
   }
   int count = 0;
   if(!NewsParseFeed(body, count))
   {
      g_news_last_fetch_ok = false;
      g_news_last_error = http_code;
      return false;
   }
   g_news_count = count;
   for(int i = 0; i < count; i++)
   {
      g_news_items[i].when_local = g_news_stage[i].when_local;
      g_news_items[i].currency = g_news_stage[i].currency;
      g_news_items[i].title = g_news_stage[i].title;
   }
   NewsSortItems();
   g_news_have_data = true;
   g_news_last_fetch_ok = true;
   g_news_using_cache = false;
   g_news_last_error = 0;
   NewsSaveCache();
   Print(StringFormat("[NEWS] fetched %d event(s) ccy=%s impact=%s", count, g_news_ccy_key, g_news_impact_key));
   return true;
}

void NewsCalRecompute()
{
   if(!input_news_close_only_enabled)
   {
      g_news_blocking = false;
      g_news_paused = false;
      g_news_next_index = -1;
      g_news_force_close = false;
      g_news_force_sec = 0;
      return;
   }
   int before_min = input_news_buffer_before_min;
   int after_min = input_news_buffer_after_min;
   if(before_min < 0)
      before_min = 0;
   if(after_min < 0)
      after_min = 0;
   if(before_min > 1440)
      before_min = 1440;
   if(after_min > 1440)
      after_min = 1440;
   int before_sec = before_min * 60;
   int after_sec = after_min * 60;
   int force_min = input_news_force_close_before_min;
   if(force_min < 0)
      force_min = 0;
   if(force_min > 1440)
      force_min = 1440;
   int force_sec = (input_news_force_close_enabled ? force_min * 60 : 0);
   datetime now = TimeLocal();
   bool blocking = false;
   bool force_close = false;
   datetime latest_end = 0;
   int next_i = -1;
   for(int i = 0; i < g_news_count; i++)
   {
      datetime start = g_news_items[i].when_local - before_sec;
      datetime endt = g_news_items[i].when_local + after_sec;
      if(endt > latest_end)
         latest_end = endt;
      bool skipped = (g_news_skip_until > now && endt <= g_news_skip_until);
      if(now >= start && now < endt && !skipped)
         blocking = true;
      if(force_sec > 0 && !skipped && now >= (g_news_items[i].when_local - force_sec) && now < g_news_items[i].when_local)
         force_close = true;
      if(next_i < 0 && endt > now && !skipped)
         next_i = i;
   }
   bool paused = false;
   if(!g_news_have_data)
      paused = true;
   else if(!g_news_last_fetch_ok && (g_news_count == 0 || latest_end <= now))
      paused = true;
   if(paused)
   {
      blocking = false;
      force_close = false;
   }
   if(blocking != g_news_blocking || paused != g_news_paused)
   {
      Print(StringFormat("[NEWS] close-only %s | paused=%s | events=%d",
                         blocking ? "ON" : "OFF",
                         paused ? "yes" : "no",
                         g_news_count));
   }
   if(force_close != g_news_force_close)
      Print(StringFormat("[NEWS] force-close %s", force_close ? "ON" : "OFF"));
   g_news_blocking = blocking;
   g_news_paused = paused;
   g_news_force_close = force_close;
   g_news_force_sec = force_sec;
   g_news_next_index = next_i;
   g_news_before_sec = before_sec;
   g_news_after_sec = after_sec;
}

bool NewsCalIsBlocking()
{
   if(!input_news_close_only_enabled || !g_news_master)
      return false;
   NewsCalRecompute();
   return g_news_blocking;
}

bool NewsCalShouldForceClose()
{
   if(!input_news_close_only_enabled || !g_news_master || !input_news_force_close_enabled)
      return false;
   NewsCalRecompute();
   return g_news_force_close;
}

bool NewsCalTakeForceClose()
{
   if(!NewsCalShouldForceClose())
      return false;
   datetime now = TimeLocal();
   int elapsed = (int)(now - g_news_force_sent);
   if(g_news_force_sent > 0 && elapsed >= 0 && elapsed < 20)
      return false;
   g_news_force_sent = now;
   return true;
}

bool NewsCalDismissCurrent()
{
   if(!input_news_close_only_enabled || !g_news_master)
      return false;
   NewsCalRecompute();
   if(!g_news_blocking)
      return false;
   datetime now = TimeLocal();
   datetime until = now;
   for(int i = 0; i < g_news_count; i++)
   {
      datetime start = g_news_items[i].when_local - g_news_before_sec;
      datetime endt = g_news_items[i].when_local + g_news_after_sec;
      if(now >= start && now < endt && endt > until)
         until = endt;
   }
   if(until <= now)
      return false;
   g_news_skip_until = until;
   NewsCalRecompute();
   Print(StringFormat("[NEWS] close-only left early until %s (+7). Later events still arm.",
                      TimeToString(g_news_skip_until, TIME_DATE|TIME_MINUTES)));
   return true;
}

void NewsCalPoll()
{
   if(!input_news_close_only_enabled || !g_news_master)
      return;
   int wait_sec = input_news_refresh_hours * 3600;
   if(input_news_refresh_hours < 0)
      wait_sec = 12 * 3600;
   if(!g_news_last_fetch_ok)
      wait_sec = NEWS_CAL_RETRY_SEC;
   if(input_news_refresh_hours == 0 && g_news_last_fetch_ok)
      wait_sec = 0;
   if(wait_sec > 0 && g_news_last_attempt > 0 && (TimeLocal() - g_news_last_attempt) >= wait_sec)
   {
      bool url_blocked = false;
      if(!NewsCalFetch(url_blocked) && !g_news_have_data)
         NewsLoadCache();
   }
   NewsCalRecompute();
}

bool NewsCalOnInit(const bool is_master)
{
   g_news_master = is_master;
   if(!input_news_close_only_enabled || !is_master)
      return true;
   bool url_blocked = false;
   bool ok = NewsCalFetch(url_blocked);
   if(url_blocked)
   {
      string msg = StringFormat(
         "[NEWS] Calendar close-only is ON, but WebRequest is not allowed for:\n%s\nTools > Options > Expert Advisors > Allow WebRequest for listed URL, add that address, then reattach the EA.",
         NEWS_CAL_ALLOW_URL);
      Print(msg);
      Alert(msg);
      return false;
   }
   if(!ok)
   {
      if(!NewsLoadCache())
         Print("[NEWS] initial fetch failed and no saved calendar is available. News close-only stays paused.");
      else
         Print(StringFormat("[NEWS] initial fetch failed. Using saved calendar (%d event(s)).", g_news_count));
   }
   NewsCalRecompute();
   return true;
}

string NewsForceNote(const datetime when_local, const datetime now)
{
   if(!input_news_force_close_enabled || g_news_force_sec <= 0 || now >= when_local)
      return "";
   datetime force_at = when_local - g_news_force_sec;
   if(now >= force_at)
      return " | force close NOW";
   return StringFormat(" | force close %s | in %s",
                       TimeToString(force_at, TIME_DATE|TIME_MINUTES),
                       NewsRemain((int)(force_at - now)));
}

string NewsCalHudBlock()
{
   if(!input_news_close_only_enabled || !g_news_master)
      return "";
   NewsCalRecompute();
   if(g_news_paused)
   {
      string why = "calendar expired and refresh failed";
      if(!g_news_have_data)
         why = "no calendar data";
      if(g_news_last_error == 4060 || g_news_last_error == 4014)
         why = "WebRequest URL is not allowed";
      return "News: PAUSED - " + why + ". News close-only is off.";
   }
   string cache_note = "";
   if(!g_news_last_fetch_ok)
      cache_note = g_news_using_cache ? " | cache" : " | refresh failed";
   datetime now_hud = TimeLocal();
   if(g_news_skip_until > now_hud && !g_news_blocking)
   {
      string skipped = StringFormat("News: left early until %s (+7). Clicked Close Only.",
                                    TimeToString(g_news_skip_until, TIME_DATE|TIME_MINUTES));
      if(g_news_next_index < 0)
         return skipped + "\nNews: no later event in this calendar.";
      datetime next_at = g_news_items[g_news_next_index].when_local;
      datetime next_start = next_at - g_news_before_sec;
      if(next_start < g_news_skip_until)
         next_start = g_news_skip_until;
      return skipped + StringFormat("\nNews next: %s %s @ %s (+7) | close-only %s | in %s%s",
                                    g_news_items[g_news_next_index].currency,
                                    NewsClip(g_news_items[g_news_next_index].title, 32),
                                    TimeToString(next_at, TIME_DATE|TIME_MINUTES),
                                    TimeToString(next_start, TIME_DATE|TIME_MINUTES),
                                    NewsRemain((int)(next_start - now_hud)),
                                    NewsForceNote(next_at, now_hud));
   }
   if(g_news_next_index < 0)
   {
      return StringFormat("News: no upcoming event (%s / %s)%s",
                          g_news_ccy_key, g_news_impact_key, cache_note);
   }
   int idx = g_news_next_index;
   datetime when_local = g_news_items[idx].when_local;
   datetime start = when_local - g_news_before_sec;
   datetime endt = when_local + g_news_after_sec;
   datetime now = TimeLocal();
   int extra = 0;
   for(int i = idx + 1; i < g_news_count; i++)
   {
      if(g_news_items[i].when_local != when_local)
         break;
      extra++;
   }
   string name = g_news_items[idx].currency + " " + NewsClip(g_news_items[idx].title, 42);
   if(extra > 0)
      name += StringFormat(" +%d", extra);
   string at = TimeToString(when_local, TIME_DATE|TIME_MINUTES);
   if(now < start)
   {
      return StringFormat("News next: %s\nNews at: %s (+7) | close-only %s | in %s%s%s",
                          name,
                          at,
                          TimeToString(start, TIME_DATE|TIME_MINUTES),
                          NewsRemain((int)(start - now)),
                          NewsForceNote(when_local, now),
                          cache_note);
   }
   string force_line = "";
   if(g_news_force_close)
      force_line = "\nNews: force close open trades";
   string block = StringFormat("News: CLOSE-ONLY until %s (+7) | left %s%s\nNews now: %s @ %s (+7)%s\nNews: click Close Only to leave this window early",
                                TimeToString(endt, TIME_DATE|TIME_MINUTES),
                                NewsRemain((int)(endt - now)),
                                cache_note,
                                name,
                                at,
                                force_line);
   for(int j = idx + 1; j < g_news_count; j++)
   {
      if(g_news_items[j].when_local <= when_local)
         continue;
      datetime later_start = g_news_items[j].when_local - g_news_before_sec;
      if(g_news_items[j].when_local + g_news_after_sec <= now)
         continue;
      block += StringFormat("\nNews after: %s %s @ %s (+7) | in %s",
                            g_news_items[j].currency,
                            NewsClip(g_news_items[j].title, 32),
                            TimeToString(g_news_items[j].when_local, TIME_DATE|TIME_MINUTES),
                            NewsRemain((int)(later_start - now)));
      break;
   }
   return block;
}

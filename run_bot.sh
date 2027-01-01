#!/bin/bash
set -e
export GITHUB_WORKSPACE=$(pwd)
export WORKFLOW_START_TIME=$(date +%s)
export GITHUB_TOKEN="$GH_TOKEN"
export GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-a03837253-sudo/ardalan-bot-public}"

unzip -o ArdalanBot_CLEAN.zip -d repo_extract
MAIN_PY=$(find repo_extract -name main.py -type f | head -n 1)
if [ -z "$MAIN_PY" ]; then echo "ERROR: main.py not found"; exit 1; fi
export BOT_SRC_DIR=$(dirname "$MAIN_PY")

python3 -m pip install --prefer-binary --disable-pip-version-check --no-build-isolation spluspy==2.2.12 Telethon==1.46.0

cat << 'PYEOF' > /tmp/patch_main.py
import os, re
p = os.path.join(os.environ['BOT_SRC_DIR'], 'main.py')
with open(p, 'r', encoding='utf-8') as f:
    text = f.read()

MARKER = "# _ALL_LOOPS_PERSIST_PATCH_v13"
if MARKER not in text:
    print("Patching main.py v13...")

    def patch_selfdisable(src, running_key):
        pattern = re.compile(
            r'(if not [^\n]+:\n)'
            r'([ \t]+)STATE\["' + re.escape(running_key) + r'"\] = False\n'
            r'\2save_state\(\)\n'
            r'\2break\b'
        )
        return pattern.subn(r'\1\2await asyncio.sleep(2)\n\2continue', src)

    for rk in ('forward_running', 'counter_running', 'spam_running', 'enemy_running'):
        text, n = patch_selfdisable(text, rk)
        print("self-disable patch %s: %d" % (rk, n))

    def inject_after(src, marker, injections):
        lines = src.split('\n')
        out = []
        count = 0
        for line in lines:
            out.append(line)
            if line.strip() == marker:
                base_indent = line[:len(line) - len(line.lstrip())] + '    '
                for inj in injections:
                    out.append(base_indent + inj)
                count += 1
        return '\n'.join(out), count

    text, n = inject_after(text, 'elif text == "/afi":', ['STATE["afi_enabled"] = True', 'save_state()'])
    print("/afi handler patch:", n)

    text, n = inject_after(text, 'elif text in ("/afioff", "/afiof", "/afistop", "/afi off"):', ['STATE["afi_enabled"] = False', 'save_state()'])
    print("/afioff handler patch:", n)

    auto_block = r'''client.start()

# ===== SHARED MB & AUTO START (v13) =====
import os as _os, json as _json, time as _time
_SHARED_DIR = _os.path.join(_os.environ.get("GITHUB_WORKSPACE", "/tmp"), "shared_mb")
try:
    _os.makedirs(_SHARED_DIR, exist_ok=True)
except Exception as _e:
    print("shared_mb mkdir err:", _e)

_SESSION_RAW = _os.environ.get("SESSION", "") or globals().get("SESSION", "") or ""
_SESSION_SHORT = _SESSION_RAW.replace("_session", "") if "_session" in _SESSION_RAW else _SESSION_RAW
print("shared_mb init: session_raw=%s short=%s dir=%s" % (_SESSION_RAW, _SESSION_SHORT, _SHARED_DIR))

async def _shared_pull_watcher():
    while True:
        try:
            req_path = _os.path.join(_SHARED_DIR, _SESSION_SHORT + "_request.json")
            resp_path = _os.path.join(_SHARED_DIR, _SESSION_SHORT + "_response.json")
            if _os.path.exists(req_path):
                try:
                    with open(req_path, "r") as f:
                        req = _json.load(f)
                    _os.remove(req_path)
                except Exception as _e:
                    print("shared_mb req read err:", _e)
                    await asyncio.sleep(1)
                    continue

                req_id = str(req.get("id", ""))
                pv_name = str(req.get("pv_name", "")).strip()
                delete_after = bool(req.get("delete_after", True))
                resp = {"id": req_id, "success": False, "error": "unknown"}

                try:
                    found_id = None
                    for d in STATE.get("dialogs_cache", []):
                        if isinstance(d, dict):
                            dn = str(d.get("name", "")).strip().lower()
                            if dn == pv_name.lower() or str(d.get("id", "")) == pv_name:
                                found_id = d.get("id")
                                break

                    if not found_id:
                        resp = {"id": req_id, "success": False, "error": "PV not found: " + pv_name}
                    else:
                        try:
                            eid = int(found_id)
                        except Exception:
                            eid = found_id
                        entity = await client.get_entity(eid)
                        msgs = await client.get_messages(entity, limit=1)
                        if not msgs:
                            resp = {"id": req_id, "success": False, "error": "no messages in PV"}
                        else:
                            m = msgs[0]
                            resp = {
                                "id": req_id,
                                "success": True,
                                "message": m.message or "",
                                "msg_id": m.id,
                                "date": str(m.date),
                                "from_id": m.sender_id,
                            }
                            if m.media:
                                resp["has_media"] = True
                                mt = "media"
                                if getattr(m, "photo", None): mt = "photo"
                                elif getattr(m, "voice", None): mt = "voice"
                                elif getattr(m, "video", None): mt = "video"
                                elif getattr(m, "audio", None): mt = "audio"
                                elif getattr(m, "sticker", None): mt = "sticker"
                                elif getattr(m, "document", None): mt = "document"
                                resp["media_type"] = mt
                            if delete_after:
                                try:
                                    await client.delete_messages(entity, [m.id])
                                    resp["deleted"] = True
                                except Exception as de:
                                    resp["deleted"] = False
                                    resp["delete_error"] = str(de)
                except Exception as e:
                    resp = {"id": req_id, "success": False, "error": type(e).__name__ + ": " + str(e)}

                try:
                    with open(resp_path, "w") as f:
                        _json.dump(resp, f)
                    print("shared_mb response written:", req_id)
                except Exception as _e:
                    print("shared_mb resp write err:", _e)
        except Exception as _e:
            print("shared_mb outer err:", _e)
        await asyncio.sleep(1.5)

async def _pull_cmd_handle(event):
    try:
        txt = event.raw_text or ""
        parts = txt.split(None, 2)
        if len(parts) < 3:
            await event.reply("Usage: /pull <session> <pv_name> [keep]\nExample: /pull acc2 Ali")
            return
        target_short = parts[1].strip().lower().replace("_session", "")
        if target_short == "vx":
            target_short = "vx_self"
        pv_name = parts[2].strip()
        delete_after = True
        if pv_name.lower().endswith(" keep"):
            pv_name = pv_name[:-5].strip()
            delete_after = False

        req_id = str(int(_time.time())) + "_" + str(_os.getpid())
        req_path = _os.path.join(_SHARED_DIR, target_short + "_request.json")
        resp_path = _os.path.join(_SHARED_DIR, target_short + "_response.json")
        if _os.path.exists(resp_path):
            try: _os.remove(resp_path)
            except Exception: pass
        with open(req_path, "w") as f:
            _json.dump({"id": req_id, "pv_name": pv_name, "delete_after": delete_after}, f)
        await event.reply("Pulling from %s / %s ..." % (target_short, pv_name))

        for _ in range(40):
            await asyncio.sleep(0.5)
            if _os.path.exists(resp_path):
                try:
                    with open(resp_path, "r") as f:
                        resp = _json.load(f)
                    if str(resp.get("id", "")) == req_id:
                        try: _os.remove(resp_path)
                        except Exception: pass
                        if resp.get("success"):
                            msg_body = resp.get("message", "") or "(empty)"
                            out = "From %s (%s):\n\n%s" % (pv_name, target_short, msg_body)
                            if resp.get("has_media"):
                                out += "\n\n[Media: %s]" % resp.get("media_type", "media")
                            if resp.get("deleted"):
                                out += "\n\nDeleted from source"
                            elif resp.get("delete_error"):
                                out += "\n\nDelete failed: " + str(resp.get("delete_error"))
                            await event.reply(out)
                        else:
                            await event.reply("Error: " + str(resp.get("error", "unknown")))
                        return
                except Exception:
                    pass
        await event.reply("Timeout waiting for response")
    except Exception as e:
        print("pull_cmd err:", e)
        try:
            await event.reply("Error: " + str(e))
        except Exception:
            pass

async def _auto_start_and_run():
    try:
        asyncio.create_task(_shared_pull_watcher())
        print("shared_mb watcher started for", _SESSION_SHORT)
    except Exception as _e:
        print("shared_mb watcher err:", _e)

    if _SESSION_SHORT == "vx_self":
        try:
            from telethon import events as _tel_events
            client.add_event_handler(_pull_cmd_handle, _tel_events.NewMessage(pattern=r"^/pull\s+"))
            print("shared_mb /pull handler registered on vx_self")
        except Exception as _e:
            print("shared_mb /pull handler err:", _e)

    try:
        if STATE.get("forward_running") and STATE.get("picked_forward_msgs") and STATE.get("forward_targets"):
            if not globals().get("_FWD_TASK_ACTIVE"):
                asyncio.create_task(forward_loop())
                print("auto-started forward_loop")
    except Exception as e:
        print("auto-start forward err:", e)

    try:
        if STATE.get("counter_running") and STATE.get("counter_msgs") and STATE.get("counter_targets"):
            asyncio.create_task(counter_loop())
            print("auto-started counter_loop")
    except Exception as e:
        print("auto-start counter err:", e)

    try:
        if STATE.get("spam_running") and STATE.get("spam_text") and STATE.get("spam_targets"):
            asyncio.create_task(spam_loop())
            print("auto-started spam_loop")
    except Exception as e:
        print("auto-start spam err:", e)

    try:
        if STATE.get("enemy_running") and STATE.get("enemy_msgs") and STATE.get("enemy_targets"):
            asyncio.create_task(enemy_loop())
            print("auto-started enemy_loop")
    except Exception as e:
        print("auto-start enemy err:", e)

    try:
        if STATE.get("clock_on"):
            try:
                if not CLOCK_TASKS.get("started"):
                    CLOCK_TASKS["started"] = True
                    asyncio.create_task(_clock_loop())
                    print("auto-started _clock_loop")
            except NameError:
                asyncio.create_task(_clock_loop())
                print("auto-started _clock_loop")
    except Exception as e:
        print("auto-start clock err:", e)

    try:
        afi_enabled = STATE.get("afi_enabled")
        if afi_enabled is None:
            afi_active = any(STATE.get(k) for k in (
                "afi_targets", "afi_chats", "afi_groups", "afi_gids",
                "afi_contacts", "afi_target_ids", "afi_chat_ids", "afi_ids", "afi_list", "afi_watch"
            ))
        else:
            afi_active = bool(afi_enabled)
        if afi_active and STATE.get("afi_interval"):
            try:
                if not AFI_TASKS.get("started"):
                    AFI_TASKS["started"] = True
                    asyncio.create_task(afi_loop(client))
                    print("auto-started afi_loop")
            except NameError:
                asyncio.create_task(afi_loop(client))
                print("auto-started afi_loop")
    except Exception as e:
        print("auto-start afi err:", e)

try:
    _loop = getattr(client, "loop", None) or asyncio.get_event_loop()
    _loop.create_task(_auto_start_and_run())
    print("auto-start scheduled")
except Exception as e:
    print("auto-start schedule err:", e)

client.run_until_disconnected()'''

    text, n = re.subn(
        r'client\.start\(\)\s*\n\s*client\.run_until_disconnected\(\)',
        lambda m: auto_block,
        text
    )
    print("auto-start block:", n)
    text = MARKER + "\n" + text
    with open(p, 'w', encoding='utf-8') as f:
        f.write(text)
    print("main.py patched successfully")
PYEOF

python3 /tmp/patch_main.py

rm -rf backup_extract
mkdir -p backup_extract
BACKUP_FILE=""
if git fetch origin state-backup 2>/dev/null; then
  if git show origin/state-backup:bot_backup.enc > /tmp/restored.enc 2>/dev/null; then
    if [ -s /tmp/restored.enc ]; then
      BACKUP_FILE="/tmp/restored.enc"
      echo "Backup found on state-backup"
    fi
  fi
fi
if [ -z "$BACKUP_FILE" ] && [ -s bot_backup.enc ]; then
  BACKUP_FILE="bot_backup.enc"
  echo "Fallback: main branch backup"
fi
if [ -n "$BACKUP_FILE" ] && [ -n "$BACKUP_PASS" ]; then
  openssl enc -d -aes-256-cbc -pbkdf2 -pass pass:"$BACKUP_PASS" -in "$BACKUP_FILE" | tar -xzf - -C backup_extract
  echo "Backup decrypted"
fi

: > sessions.txt
for key in $(echo "$ALL_SECRETS" | jq -r 'keys[] | select(startswith("SESSION_"))'); do
  b64=$(echo "$ALL_SECRETS" | jq -r --arg k "$key" '.[$k]')
  if [ -z "$b64" ] || [ "$b64" = "null" ]; then continue; fi
  base_name=$(echo "${key#SESSION_}" | tr '[:upper:]' '[:lower:]')
  sess_name="${base_name}_session"
  work_dir="work_${sess_name}"
  out_file="${sess_name}.spluspy"
  rm -rf "$work_dir"
  cp -a "$BOT_SRC_DIR" "$work_dir"
  restored=0
  if [ -d "backup_extract/$sess_name" ]; then
    for f in backup_extract/$sess_name/*.spluspy backup_extract/$sess_name/state_*.json backup_extract/$sess_name/*_dump.txt; do
      if [ -f "$f" ] && [ -s "$f" ]; then cp -f "$f" "$work_dir/"; fi
    done
    if [ -s "$work_dir/$out_file" ]; then restored=1; echo "Restored state for $sess_name"; fi
  fi
  if [ "$restored" -eq 0 ]; then
    printf '%s' "$b64" | tr -d ' \t\r\n' | base64 -d | gunzip > "$work_dir/$out_file"
    if [ ! -s "$work_dir/$out_file" ]; then echo "ERROR: empty session $out_file"; exit 1; fi
    echo "Initial session for $sess_name"
  fi
  if [ "$sess_name" != "vx_self_session" ]; then rm -f "$work_dir/state_vx_self_session.json"; fi
  rm -f "$work_dir"/*-journal "$work_dir"/*-wal "$work_dir"/*-shm 2>/dev/null || true
  echo "$sess_name" >> sessions.txt
done

if [ ! -s sessions.txt ]; then echo "ERROR: no sessions"; exit 1; fi

PIDS=""
while IFS= read -r sess; do
  if [ -n "$sess" ] && [ -f "work_${sess}/${sess}.spluspy" ]; then
    (cd "work_${sess}" && exec env SESSION="$sess" python -u main.py > "../bot_${sess}.log" 2>&1) &
    PIDS="$PIDS $!"
    echo "Started $sess PID=$!"
  fi
done < sessions.txt

set +e

auto_backup() {
  while true; do
    sleep 15
    if [ -z "$BACKUP_PASS" ]; then continue; fi
    rm -rf /tmp/state_stage /tmp/state_repo /tmp/bot_backup.enc
    mkdir -p /tmp/state_stage /tmp/state_repo
    for wd in work_*; do
      if [ -d "$wd" ]; then
        sess=${wd#work_}
        mkdir -p "/tmp/state_stage/$sess"
        for f in "$wd"/*.spluspy "$wd"/state_*.json "$wd"/*_dump.txt; do
          if [ -f "$f" ] && [ -s "$f" ]; then cp -f "$f" "/tmp/state_stage/$sess/" 2>/dev/null; fi
        done
      fi
    done
    if [ -n "$(ls -A /tmp/state_stage 2>/dev/null)" ]; then
      tar -czf /tmp/state_stage.tar.gz -C /tmp/state_stage . 2>/dev/null
      if [ -s /tmp/state_stage.tar.gz ]; then
        openssl enc -aes-256-cbc -pbkdf2 -salt -pass pass:"$BACKUP_PASS" -in /tmp/state_stage.tar.gz -out /tmp/bot_backup.enc 2>/dev/null
      fi
    fi
    if [ -s /tmp/bot_backup.enc ]; then
      cd /tmp/state_repo
      git init -q
      git config user.name "github-actions[bot]"
      git config user.email "github-actions[bot]@users.noreply.github.com"
      git checkout -q -b state-backup
      cp -f /tmp/bot_backup.enc ./bot_backup.enc
      git add bot_backup.enc
      git commit -q -m "state backup $(date -u +%s)" 2>/dev/null
      git remote remove origin 2>/dev/null
      git remote add origin "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git"
      git push -q --force origin state-backup 2>/dev/null
      cd "$GITHUB_WORKSPACE"
    fi
  done
}
auto_backup &
BACKUP_PID=$!

cleanup() {
  kill "$BACKUP_PID" 2>/dev/null
  for pid in $PIDS; do kill -INT "$pid" 2>/dev/null; done
  sleep 2
  for pid in $PIDS; do kill -TERM "$pid" 2>/dev/null; done
  sleep 1
  for pid in $PIDS; do kill -9 "$pid" 2>/dev/null; done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for i in $(seq 1 1440); do
  alive=0
  for pid in $PIDS; do
    if kill -0 "$pid" 2>/dev/null; then alive=1; break; fi
  done
  if [ "$alive" -eq 0 ]; then echo "Bots exited after $((i*10))s"; break; fi
  sleep 10
done

cleanup
trap - EXIT

if [ -n "$BACKUP_PASS" ]; then
  rm -rf /tmp/final_stage
  mkdir -p /tmp/final_stage
  for wd in work_*; do
    if [ -d "$wd" ]; then
      sess=${wd#work_}
      mkdir -p "/tmp/final_stage/$sess"
      for f in "$wd"/*.spluspy "$wd"/state_*.json "$wd"/*_dump.txt; do
        if [ -f "$f" ] && [ -s "$f" ]; then cp -f "$f" "/tmp/final_stage/$sess/" 2>/dev/null; fi
      done
    fi
  done
  if [ -n "$(ls -A /tmp/final_stage 2>/dev/null)" ]; then
    tar -czf /tmp/final_stage.tar.gz -C /tmp/final_stage . 2>/dev/null
    openssl enc -aes-256-cbc -pbkdf2 -salt -pass pass:"$BACKUP_PASS" -in /tmp/final_stage.tar.gz -out bot_backup.enc 2>/dev/null
    rm -rf /tmp/final_repo
    mkdir -p /tmp/final_repo
    cd /tmp/final_repo
    git init -q
    git config user.name "github-actions[bot]"
    git config user.email "github-actions[bot]@users.noreply.github.com"
    git checkout -q -b state-backup
    cp -f "$GITHUB_WORKSPACE/bot_backup.enc" ./bot_backup.enc
    git add bot_backup.enc
    git commit -q -m "final backup $(date -u +%s)" 2>/dev/null
    git remote add origin "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git"
    git push -q --force origin state-backup 2>/dev/null
    cd "$GITHUB_WORKSPACE"
  fi
fi

rm -rf repo_extract backup_extract work_* shared_mb 2>/dev/null
rm -f *.spluspy *.session state_*.json 2>/dev/null

date -u +"%Y-%m-%dT%H:%M:%SZ" > .last_run
git config user.name "github-actions[bot]"
git config user.email "github-actions[bot]@users.noreply.github.com"
git add .last_run 2>/dev/null
if [ -f bot_backup.enc ]; then git add bot_backup.enc; fi
git commit -m "final save [skip ci]" 2>/dev/null
for a in 1 2 3; do
  if git push origin HEAD:main 2>/dev/null; then break; fi
  git pull --rebase --autostash origin main 2>/dev/null
  sleep 2
done

ELAPSED=$(($(date +%s) - WORKFLOW_START_TIME))
if [ "$ELAPSED" -ge 600 ] && [ -n "$PAT_TRIGGER" ]; then
  curl -s --max-time 15 -X POST \
    -H "Authorization: Bearer $PAT_TRIGGER" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/repos/${GITHUB_REPOSITORY}/actions/workflows/run.yml/dispatches" \
    -d '{"ref":"main"}' || true
fi

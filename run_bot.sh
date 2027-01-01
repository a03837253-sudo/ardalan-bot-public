#!/bin/bash
set -e
export WORKFLOW_START_TIME=$(date +%s)
export GITHUB_WORKSPACE=$(pwd)
export GITHUB_TOKEN=$GH_TOKEN

unzip -o ArdalanBot_CLEAN.zip -d repo_extract
MAIN_PY=$(find repo_extract -name main.py -type f | head -n 1)
export BOT_SRC_DIR=$(dirname "$MAIN_PY")

python3 patch_bot.py

rm -rf backup_extract
mkdir -p backup_extract
BACKUP_FILE=""
if git fetch origin state-backup 2>/dev/null; then
  if git show origin/state-backup:bot_backup.enc > /tmp/restored.enc 2>/dev/null; then
    if [ -s /tmp/restored.enc ]; then
      BACKUP_FILE="/tmp/restored.enc"
    fi
  fi
fi
if [ -z "$BACKUP_FILE" ] && [ -s bot_backup.enc ]; then
  BACKUP_FILE="bot_backup.enc"
fi
if [ -n "$BACKUP_FILE" ] && [ -n "$BACKUP_PASS" ]; then
  openssl enc -d -aes-256-cbc -pbkdf2 -pass pass:"$BACKUP_PASS" -in "$BACKUP_FILE" | tar -xzf - -C backup_extract
fi

: > sessions.txt
for key in $(echo "$ALL_SECRETS" | jq -r 'keys[] | select(startswith("SESSION_"))'); do
  b64=$(echo "$ALL_SECRETS" | jq -r --arg k "$key" '.[$k]')
  if [ -z "$b64" ] || [ "$b64" = "null" ]; then
    continue
  fi
  base_name=$(echo "${key#SESSION_}" | tr '[:upper:]' '[:lower:]')
  sess_name="${base_name}_session"
  work_dir="work_${sess_name}"
  out_file="${sess_name}.spluspy"
  rm -rf "$work_dir"
  cp -a "$BOT_SRC_DIR" "$work_dir"
  restored=0
  if [ -d "backup_extract/$sess_name" ]; then
    for f in backup_extract/$sess_name/*.spluspy backup_extract/$sess_name/state_*.json backup_extract/$sess_name/*_dump.txt; do
      if [ -f "$f" ] && [ -s "$f" ]; then
        cp -f "$f" "$work_dir/"
      fi
    done
    if [ -s "$work_dir/$out_file" ]; then
      restored=1
    fi
  fi
  if [ "$restored" -eq 0 ]; then
    printf '%s' "$b64" | tr -d ' \t\r\n' | base64 -d | gunzip > "$work_dir/$out_file"
  fi
  if [ "$sess_name" != "vx_self_session" ]; then
    rm -f "$work_dir/state_vx_self_session.json"
  fi
  rm -f "$work_dir"/*-journal "$work_dir"/*-wal "$work_dir"/*-shm 2>/dev/null || true
  echo "$sess_name" >> sessions.txt
done

PIDS=""
while IFS= read -r sess; do
  if [ -n "$sess" ] && [ -f "work_${sess}/${sess}.spluspy" ]; then
    (cd "work_${sess}" && exec env SESSION="$sess" python -u main.py > "../bot_${sess}.log" 2>&1) &
    PIDS="$PIDS $!"
  fi
done < sessions.txt

auto_backup() {
  while true; do
    sleep 15
    if [ -z "$BACKUP_PASS" ]; then
      continue
    fi
    rm -rf /tmp/state_stage /tmp/state_repo /tmp/bot_backup.enc
    mkdir -p /tmp/state_stage /tmp/state_repo
    for wd in work_*; do
      if [ -d "$wd" ]; then
        sess=${wd#work_}
        mkdir -p "/tmp/state_stage/$sess"
        for f in "$wd"/*.spluspy "$wd"/state_*.json "$wd"/*_dump.txt; do
          if [ -f "$f" ] && [ -s "$f" ]; then
            cp -f "$f" "/tmp/state_stage/$sess/" 2>/dev/null || true
          fi
        done
      fi
    done
    if [ -n "$(ls -A /tmp/state_stage 2>/dev/null)" ]; then
      tar -czf /tmp/state_stage.tar.gz -C /tmp/state_stage . 2>/dev/null || true
      if [ -s /tmp/state_stage.tar.gz ]; then
        openssl enc -aes-256-cbc -pbkdf2 -salt -pass pass:"$BACKUP_PASS" -in /tmp/state_stage.tar.gz -out /tmp/bot_backup.enc 2>/dev/null || true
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
      git commit -q -m "state backup $(date -u +%s)" || true
      git remote add origin "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git" 2>/dev/null || true
      git push -q --force origin state-backup 2>/dev/null || true
      cd "$GITHUB_WORKSPACE"
    fi
  done
}
auto_backup &
BACKUP_PID=$!

cleanup() {
  kill "$BACKUP_PID" 2>/dev/null || true
  for pid in $PIDS; do
    kill -INT "$pid" 2>/dev/null || true
  done
  sleep 2
  for pid in $PIDS; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  sleep 1
  for pid in $PIDS; do
    kill -9 "$pid" 2>/dev/null || true
  done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for i in $(seq 1 1440); do
  alive=0
  for pid in $PIDS; do
    if kill -0 "$pid" 2>/dev/null; then
      alive=1
      break
    fi
  done
  if [ "$alive" -eq 0 ]; then
    break
  fi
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
        if [ -f "$f" ] && [ -s "$f" ]; then
          cp -f "$f" "/tmp/final_stage/$sess/" 2>/dev/null || true
        fi
      done
    fi
  done
  if [ -n "$(ls -A /tmp/final_stage 2>/dev/null)" ]; then
    tar -czf /tmp/final_stage.tar.gz -C /tmp/final_stage . 2>/dev/null || true
    openssl enc -aes-256-cbc -pbkdf2 -salt -pass pass:"$BACKUP_PASS" -in /tmp/final_stage.tar.gz -out bot_backup.enc 2>/dev/null || true
    rm -rf /tmp/final_repo
    mkdir -p /tmp/final_repo
    cd /tmp/final_repo
    git init -q
    git config user.name "github-actions[bot]"
    git config user.email "github-actions[bot]@users.noreply.github.com"
    git checkout -q -b state-backup
    cp -f "$GITHUB_WORKSPACE/bot_backup.enc" ./bot_backup.enc
    git add bot_backup.enc
    git commit -q -m "final backup $(date -u +%s)" || true
    git remote add origin "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git" 2>/dev/null || true
    git push -q --force origin state-backup 2>/dev/null || true
    cd "$GITHUB_WORKSPACE"
  fi
fi

rm -rf repo_extract backup_extract work_* shared_mb 2>/dev/null || true
rm -f *.spluspy *.session state_*.json 2>/dev/null || true
date -u +"%Y-%m-%dT%H:%M:%SZ" > .last_run
git config user.name "github-actions[bot]"
git config user.email "github-actions[bot]@users.noreply.github.com"
git add .last_run
if [ -f bot_backup.enc ]; then
  git add bot_backup.enc
fi
git commit -m "final save [skip ci]" || true
git push origin HEAD:main || true

ELAPSED=$(($(date +%s) - WORKFLOW_START_TIME))
if [ "$ELAPSED" -ge 600 ] && [ -n "$PAT_TRIGGER" ]; then
  curl -s --max-time 15 -X POST -H "Authorization: Bearer $PAT_TRIGGER" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" "https://api.github.com/repos/${GITHUB_REPOSITORY}/actions/workflows/run.yml/dispatches" -d '{"ref":"main"}' || true
fi

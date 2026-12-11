# PPDM 백업 모니터

PPDM(PowerProtect Data Manager) 백업 이력을 조회하는 TUI / CLI 셸 스크립트입니다.

- 스크립트: `ppdm_backup_monitor.sh` (파일 이름은 바꾸지 않습니다. 버전은 Git 태그로 관리합니다.)
- 버전 태그: `v1.0` (원본), `v1.1` (리뷰 수정본)

## 이 저장소가 유일한 원본입니다

Claude와 Google Antigravity 양쪽에서 작업하므로, 파일을 메신저나 업로드로 주고받지 말고 항상 이 저장소를 기준으로 합니다.
`script(v1.2).sh` 처럼 버전을 파일 이름에 붙이지 않습니다.

## 자동 pull

- **Antigravity**: 폴더를 열면 `.vscode/tasks.json`이 `git pull --ff-only`를 자동 실행합니다. 처음 한 번 "자동 작업 허용" 질문이 나오면 허용하세요. 3분마다 원격 변경도 자동으로 확인합니다(`git.autofetch`).
- **Antigravity 에이전트 / Claude**: `AGENTS.md` 규칙에 따라 작업 시작 전에 먼저 pull합니다. Claude Code는 `.claude/settings.json`의 SessionStart 훅으로 세션 시작 때 자동 pull합니다.
- `--ff-only`라서 로컬에 커밋 안 한 변경이나 갈라진 이력이 있으면 덮어쓰지 않고 멈춥니다. 그때는 아래 "충돌이 났을 때"를 보세요.

## 꼬이지 않게 작업하는 순서

1. **작업 전에 항상 최신 받기**
   ```bash
   git switch main
   git pull
   ```
2. **변경마다 브랜치 만들기** (예: `fix/로그-경로`, `feat/csv-출력`)
   ```bash
   git switch -c fix/짧은-설명
   ```
3. **작게, 자주 커밋하기.** 한 커밋에는 한 가지 변경만 담습니다.
   ```bash
   bash -n ppdm_backup_monitor.sh   # 문법 검사
   git add ppdm_backup_monitor.sh
   git commit -m "fix: 무엇을 왜 고쳤는지"
   git push -u origin fix/짧은-설명
   ```
4. **GitHub에서 Pull Request로 main에 합치기.** 합친 뒤 브랜치는 지웁니다.
5. **동시에 두 곳에서 같은 브랜치를 고치지 않기.** Claude에서 작업 중이면 Antigravity는 다른 브랜치를 쓰거나 기다립니다.
6. **새 버전을 낼 때 태그 붙이기**
   ```bash
   git tag -a v1.2 -m "v1.2: 변경 요약"
   git push origin v1.2
   ```

## 충돌이 났을 때

```bash
git switch fix/내-브랜치
git pull --rebase origin main   # 충돌 표시(<<<<<<<)를 정리한 뒤
git add ppdm_backup_monitor.sh
git rebase --continue
git push --force-with-lease
```

## 줄바꿈(LF)

`.gitattributes`가 `.sh` 파일을 항상 LF로 유지합니다. Windows에서 CRLF로 저장되면 서버에서 `$'\r': command not found` 오류가 납니다.
에디터 설정에서도 줄바꿈을 LF로 두세요.

## 특정 버전 받기

```bash
git checkout v1.0 -- ppdm_backup_monitor.sh   # v1.0 파일로 되돌려 보기
git diff v1.0 v1.1                              # 버전 간 차이
```

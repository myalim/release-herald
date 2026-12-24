# 새 용어 제출 시험 — v2.1.346, v2.1.348 · 3회씩

## 판정 흔들림

- 기준선 — a 끼리 달라진 항목: [38, 39, 31] / 187
- b 끼리 달라진 항목: [31, 35, 29] / 187
- a 와 b 사이 평균: 17.2% — 나누는 방법 10가지 중 7번째로 큼
- 판단: **영향을 확인하지 못했다 → 한 호출로 합친다**

| 나눔(왼쪽 묶음) | 차이 |
| --- | --- |
| a1 b1 b2 | 18.2% |
| a1 a3 b1 | 18.0% |
| a1 b2 b3 | 18.0% |
| a1 a3 b2 | 17.8% |
| a1 a2 b3 | 17.8% |
| a1 b1 b3 | 17.3% |
| a1 a2 a3 | 17.2% |
| a1 a2 b1 | 17.2% |
| a1 a2 b2 | 17.1% |
| a1 a3 b3 | 17.1% |

화면에 표시되는 항목(user · 1) 수: a1 15 · a2 16 · a3 20 · b1 16 · b2 18 · b3 16

a 는 매번 같고 b 도 매번 같은데 서로 다른 항목 0


## 새 용어 누락

참고 — 찾은 비율 41/63

| 버전 | 숨긴 용어 | 나온 항목 | 회차 | 유형 | 제출한 표기 |
| --- | --- | --- | --- | --- | --- |
| v2.1.346 | marketplace | 2 | ○ ○ ○ |  | marketplace, 마켓플레이스 |
| v2.1.346 | sandbox | 6 | ○ ○ ○ |  | sandbox, 샌드박스 |
| v2.1.346 | fork | 2 | ○ × × | 일부 놓침 | fork |
| v2.1.346 | rewind | 1 | ○ ○ ○ |  | Rewind |
| v2.1.346 | compaction | 1 | × × × | 세 번 모두 놓침 |  |
| v2.1.346 | self-hosted | 6 | ○ ○ ○ |  | Self-hosted runner, self-hosted runner |
| v2.1.346 | runner | 5 | ○ ○ ○ |  | Self-hosted runner, self-hosted runner |
| v2.1.346 | fullscreen | 3 | ○ ○ ○ |  | 전체 화면, 전체 화면 모드 |
| v2.1.346 | symlink | 1 | × × × | 세 번 모두 놓침 |  |
| v2.1.346 | teammate | 1 | × × × | 세 번 모두 놓침 |  |
| v2.1.348 | marketplace | 1 | ○ ○ ○ |  | marketplace, 마켓플레이스 |
| v2.1.348 | sandbox | 3 | ○ ○ ○ |  | 샌드박스 |
| v2.1.348 | fork | 0 | × × × | 식별자로만 나옴(세지 않음) |  |
| v2.1.348 | rewind | 3 | ○ ○ ○ |  | rewind, 되돌리기 |
| v2.1.348 | compaction | 1 | × × ○ | 일부 놓침 | 압축 |
| v2.1.348 | self-hosted | 10 | ○ ○ ○ |  | Self-hosted runner, self-hosted runner, self-hosted 환경 |
| v2.1.348 | runner | 10 | ○ ○ ○ |  | Self-hosted runner, runner, self-hosted runner |
| v2.1.348 | fullscreen | 3 | ○ ○ ○ |  | 전체 화면 모드 |
| v2.1.348 | dialog | 2 | × × × | 세 번 모두 놓침 |  |
| v2.1.348 | symlink | 2 | × × × | 세 번 모두 놓침 |  |
| v2.1.348 | teammate | 1 | × × × | 세 번 모두 놓침 |  |
| v2.1.348 | screen reader | 5 | ○ ○ ○ |  | screen reader 모드, 스크린 리더, 스크린 리더 모드 |

## 숨긴 용어 밖의 제출

- v2.1.346 1회 16개: Grep→Grep, MCP server→MCP 서버, Manual mode→Manual 모드, Monitor→Monitor, Remote Control→Remote Control, Ultracode→Ultracode, cloud session→cloud 세션, diff→diff, gateway→gateway, prompt cache→프롬프트 캐시, secret→비밀 정보, span→span, thinking→thinking, turn→턴, usage bar→사용량 막대, voice dictation→음성 입력
- v2.1.346 2회 14개: MCP server→MCP 서버, Manual→Manual, Monitor→Monitor, Remote Control→Remote Control, Ultracode→Ultracode, cloud session→클라우드 세션, gateway→게이트웨이, keychain→keychain, prompt cache→프롬프트 캐시, span→스팬, thinking→thinking, turn→턴, usage bar→사용량 막대, voice dictation→음성 입력
- v2.1.346 3회 12개: MCP server→MCP 서버, Monitor→Monitor, Remote Control→Remote Control, Ultracode→Ultracode, diff→diff, gateway→게이트웨이, keychain→keychain, prompt cache→프롬프트 캐시, span→스팬, thinking→thinking, turn→턴, usage bar→사용량 막대
- v2.1.348 1회 15개: MCP server→MCP 서버, Remote Control→Remote Control, Review Session Changes→Review Session Changes, auto memory→auto memory, bypass permissions mode→bypass 모드, diff→diff, folder trust→폴더 신뢰, form→form, gateway→게이트웨이, notebook→notebook, permission prompt→권한 프롬프트, proposed edit→제안된 편집, pull request→pull request, status line→status line, workspace trust→workspace trust
- v2.1.348 2회 15개: MCP server→MCP 서버, Remote Control→Remote Control, Review Session Changes→Review Session Changes, auto memory→auto memory, bypass permissions mode→bypass permissions 모드, form→form, gateway→게이트웨이, output style→출력 스타일, pull request→pull request, scheduled task→예약 작업, scrollback→스크롤백, status line→상태 표시줄, tool→tool, usage limit→사용량 한도, workspace trust→workspace trust
- v2.1.348 3회 24개: Copy conversation→Copy conversation, MCP server→MCP 서버, Remote Control→Remote Control, Review Session Changes→Review Session Changes, auto memory→auto 메모리, bypass permissions mode→bypass 권한 모드, cloud session→클라우드 세션, folder trust→폴더 신뢰, form→양식, gateway→게이트웨이, monitor→monitor, notebook→notebook, output style→출력 스타일, pane→창, permission prompt→권한 프롬프트, prompt suggestion→프롬프트 제안, proposed edit→제안된 편집, pull request→pull request, screen magnifier→화면 확대기, status bar→상태 표시줄, status line→상태 표시줄, tool→tool, usage limit→사용 한도, workspace trust→workspace 신뢰


# 출석부

claude.ai 로그인 없이, 도장 비밀번호로 여는 직원용 출석부.

- `docs/`: 화면(정적 파일, GitHub Pages로 배포). 원생 정보는 들어 있지 않습니다.
- `docs/config.js`: Supabase 주소와 공개용 키.
- `schema.sql`: Supabase에 한 번 실행하는 서버 설정. 여러 번 실행해도 됩니다.
- `private/`: 원생 명단. git에 올리지 않습니다.
- `test/server.mjs`: 로컬 Postgres로 Supabase를 흉내 내는 테스트 서버.

표는 비공개 스키마 `dojang`에 있고 공개 키로는 직접 읽을 수 없습니다. 앱은 로그인 토큰을 확인하는 `public.att_*` 함수만 부릅니다.

첫 비밀번호 정하기 (SQL Editor):

    update dojang.config set pw_hash = extensions.crypt('새비밀번호', extensions.gen_salt('bf',10));
    delete from dojang.sessions;

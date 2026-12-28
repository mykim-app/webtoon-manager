# 웹툰 링크 관리

어느 기기에서든 PIN으로 열어 작품 링크와 본 회차를 확인하는 개인용 페이지입니다.
화면은 GitHub Pages, 데이터는 Supabase에 있습니다.

## 설치

1. Supabase SQL Editor에서 `supabase/schema.sql`을 실행합니다.
2. 이어서 PIN을 설정합니다. `0000`을 원하는 PIN으로 바꿔 실행하세요. 실제 PIN은 이 저장소에 적지 마세요.

   ```sql
   insert into private.wt_config (id, pin_hash)
   values (1, extensions.crypt('0000', extensions.gen_salt('bf', 10)))
   on conflict (id) do update
     set pin_hash = excluded.pin_hash, fail_count = 0, locked_until = null;
   ```

3. `config.js`에 프로젝트 주소와 publishable 키를 넣습니다.
4. GitHub 저장소의 Settings → Pages에서 `main` 브랜치를 배포합니다.

PIN을 잊었거나 잠겼을 때도 2번을 다시 실행하면 됩니다.

## 보안

- PIN은 해시로만 DB에 저장되고, 확인도 DB 안에서 합니다.
- 5회 틀릴 때마다 15분부터 최대 24시간까지 잠깁니다.
- 접속은 12시간 뒤 또는 탭을 닫으면 끝납니다.

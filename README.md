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

## Android 공유 메뉴에서 저장

Chrome에서 페이지를 열어 **홈 화면에 설치**한 뒤, 웹툰을 보다가 **공유 → 웹툰 관리**를 누르면
같은 작품의 이전 화 주소가 지금 화로 바뀝니다. 등록하지 않은 작품은 페이지 제목으로 자동 등록합니다.
처음 한 번만 PIN을 넣습니다.

## 네이버 · 카카오 마크

DB 서버가 작품 제목을 네이버 웹툰과 카카오(다음 검색 API)에서 찾아, 제목이 같으면 자동으로 표시합니다.
카카오 마크는 REST API 키를 넣었을 때만 동작하고, 다음 검색에 나오지 않는 작품은 표시되지 않습니다.
틀리거나 빠진 마크는 작품의 ⋮에서 직접 고를 수 있고, 제목을 바꿔도 그대로 남습니다.

```sql
select vault.create_secret('REST_API_키', 'kakao_rest_key');
```

## 보안

- PIN은 해시로만 DB에 저장되고, 확인도 DB 안에서 합니다.
- 5회 틀릴 때마다 15분부터 최대 24시간까지 잠깁니다.
- 브라우저 탭의 접속은 12시간 뒤 또는 탭을 닫으면 끝납니다.
- 홈 화면에 설치한 앱은 180일 동안 로그인이 유지됩니다. **잠그기**를 누르면 바로 끝나고, 공유 저장은 계속 됩니다.
- 설치한 휴대폰에는 공유 저장만 할 수 있는 키가 저장됩니다. 휴대폰을 잃어버리면 페이지에서 PIN을 바꾸세요. 키도 함께 끊깁니다.

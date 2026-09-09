# 全文記事ストレージ移行計画

Status: Production rollout active; new writes use R2, historical backfill is staged  
Last updated: 2026-09-08

## 本番ロールアウト状況（2026-09-08）

- D1の事前ベースラインとTime Travel復旧点を取得済み。
- `subscription_stats`、本文参照列、GCテーブル、更新トリガーを本番D1へ適用済み。
- `headrss-content` R2 bucketを作成し、Workerを`CONTENT_STORAGE_MODE=r2`で稼働中。
- KoanのAtom/JSON Feedへ全文を復元し、feed-serverを認証後の短期S3署名URLリダイレクトへ変更済み。
- 現在Koanが配信している記事をR2へ移行し、検証済みのD1本文コピーを削除済み。
- 日経記事について、D1本文が`NULL`でもNative APIとGoogle Reader APIの双方からR2本文を取得できることを確認済み。
- 未読集計は全購読について再計算値との不一致0件を確認済み。
- 通常の定期fetchは購読が存在するfeedだけを対象とし、購読済みでないAll feedの重複取得を停止済み。
- それ以前の履歴本文はD1フォールバックを維持し、日次書き込み上限を超えない小バッチで段階移行する。

Wrangler 4.129.1では、複数の`CREATE TRIGGER`とmigration履歴INSERTを同じD1 Query APIリクエストへ送ると
`incomplete input`になる事象がある。本番の`0002`と`0003`は、事前に一時D1で検証したうえで
`wrangler d1 execute --remote --file`により適用し、検証後に`d1_migrations`へ記録した。

## 背景

HeadRSSでは、Google Reader互換クライアントから記事全文を読めることを要件とする。
一方、現在は記事本文をD1の`items.content`および`items.summary`へ保存しているため、
記事数と本文サイズに比例してデータベース容量が増加する。また、未読数取得とpurgeの
実装には、D1の行読み取り数・行書き込み数やWorker 1回あたりの処理量を増幅する箇所がある。

現在のコンテンツ経路は次のとおり。

```text
news-agent
  -> 記事本文をスクレイピング
  -> S3上のRSSを生成
  -> Koanが分類・スコア付け
  -> AtomフィードをS3へ生成
  -> HeadRSS CLIが取得・解析
  -> HeadRSS WorkerがD1へ保存
  -> Google Reader互換APIからクライアントへ配信
```

Koanが本文をAtomの`content`から外して短い`summary`へ変更した場合、HeadRSSの
Google Readerアダプターは`content`を優先してクライアントへ返すため、本文ではなく
スコア等の短いメタデータだけが表示される。さらに、同一`feed_id`と`guid`の既存記事は
再取り込み時に更新されない。

## 目標

- RSSクライアントで記事全文を表示できる。
- Google Reader互換APIおよびNative APIの契約を維持する。
- D1には検索、同期、ユーザー状態に必要な小さいデータだけを置く。
- 本文サイズをD1の容量制限から切り離す。
- 未読数取得やpurgeによるD1の行読み取り・書き込みを削減する。
- 移行中に既存クライアントを停止せず、問題発生時に旧経路へ戻せるようにする。
- Cloudflare Free枠での運用を可能な限り維持する。

D1 Freeではデータベースあたり500 MB、1日あたり500万行読み取り、10万行書き込みの
制限がある。D1の計測はデータ量ではなく処理した行数を基準とするため、本文をR2へ
移すだけでは読み書き制限は解決しない。

- [D1 Limits](https://developers.cloudflare.com/d1/platform/limits/)
- [D1 Pricing and row accounting](https://developers.cloudflare.com/d1/platform/pricing/)

## 目標アーキテクチャ

```text
news-agent
  -> 本文を取得
  -> Koanが分類・スコア付け
  -> Atom（本文はcontentに1回だけ格納）
  -> HeadRSS
       |- D1: 記事メタデータ、購読、既読、スター、本文参照キー
       `- R2: 本文HTML
  -> HeadRSSが必要な本文を読み出してクライアントへ返す
```

### D1の役割

- 記事ID、GUID、タイトル、URL、著者、公開日時
- feedとの所属関係
- 購読、ラベル、既読、未読、スター
- 未読集計値
- R2本文を指す`content_key`、形式、サイズ
- 必要であれば一覧表示用の短いexcerpt

### R2の役割

- 記事の全文HTML
- 本文hashをキーにした重複排除

本文キーにはSHA-256等のcontent hashを利用する。同一記事がAllフィードとカテゴリフィード
の両方から入っても、本文オブジェクトは1個だけ保存する。

R2 Freeには10 GBのストレージ、月100万回のClass A操作、月1,000万回のClass B操作が
含まれ、インターネットへの下り転送は無料である。

- [R2 Pricing](https://developers.cloudflare.com/r2/pricing/)

## 実装フェーズ

### Phase 0: ベースラインと安全策

1. D1のサイズ、日次rows read/write、新規記事数、未読集計APIの呼び出し回数を記録する。
2. D1 Time Travelまたはexportによる復旧手段を確認する。
3. purgeの削除件数、処理時間、失敗理由を構造化ログへ出す。
4. R2障害時にD1本文へ戻せるfeature flagを用意する。

### Phase 1: D1の読み書き増幅を解消する

#### purge

- Worker内部で候補がなくなるまでループしない。
- 1リクエストにつき500件程度を、集合DELETEを使って処理する。
- スター、明示的未読、購読カーソル上で未読となる記事は現在どおり保護する。
- APIは`deleted`と`has_more`を返す。
- CLIが複数のHTTPリクエストに分けて`has_more = false`まで続行する。
- 削除で参照数が0になったR2キーは、再試行可能な形で削除する。

#### 未読集計

`subscription_stats`を追加し、購読単位で少なくとも次を保持する。

- `subscription_id`
- `unread_count`
- `newest_published_at`
- `updated_at`

新着追加、既読状態変更、全件既読、購読追加・削除の際に差分更新する。
フィード別未読数はこの表を直接読み、フォルダーおよびreading-listの未読数は対象購読の
集計値を合算する。全記事と`item_states`を毎回走査しない。

既存データから集計値を再構築できる管理コマンドと、カウンター整合性テストも追加する。
対象クエリは`EXPLAIN`およびD1の実行メタデータで、記事件数ではなく購読数に比例することを
確認する。

### Phase 2: HeadRSSへR2本文ストレージを追加する

1. WorkerへR2 bindingを追加する。
2. Coreへ本文ストレージ用portを追加し、R2 adapterを実装する。
3. `items`へ次の列を追加する。
   - `content_key`
   - `content_format`
   - `content_length`
4. 取り込み時は本文をR2へ冪等に保存し、D1には参照キーを保存する。
5. D1への記事登録に失敗してR2だけ残った場合に備え、孤立オブジェクトの回収手段を用意する。
6. 読み出し時は、返却対象ページに含まれる記事だけR2から取得する。
7. 同一リクエスト内の同じ`content_key`は1回だけ取得する。
8. R2の同時取得数は6以下に制御する。
9. R2に本文がない場合は、移行期間中のみD1の`content`、次に`summary`へフォールバックする。

Google ReaderのID一覧、未読数、購読一覧等、本文を必要としないAPIではR2を読まない。
本文が必要な`stream/contents`、`stream/items/contents`、Native APIの記事取得だけをhydrateする。

Workers FreeではR2やD1等の内部サービスへのsubrequestは1リクエストあたり1,000回、
同時の外向き接続は6である。ページサイズを制限し、同時実行数を制御する。

- [Workers Limits](https://developers.cloudflare.com/workers/platform/limits/)

### Phase 3: 既存本文を移行する

1. R2対応版を「R2優先、D1フォールバック」でデプロイする。
2. 新規記事についてdual-read/writeが正しく動くことを確認する。
3. 既存D1本文を小さいバッチでR2へバックフィルする。
4. 記事件数、本文hash、欠損数を検証する。
5. 検証済みの記事からD1の`content`を小さいバッチでNULL化する。
6. 必要な短いexcerptだけ`summary`へ残す。
7. 監視期間後にD1本文フォールバックを廃止する。

バックフィルとD1本文の削除を同一工程にしない。R2への格納と検証が完了するまで、D1本文を
削除しない。

### Phase 4: Koanから全文を再配信する

R2で受けられることを確認してからKoanを変更する。

- Atomの`content`には全文HTMLを格納する。
- `summary`は短いexcerptにするか省略する。
- scoreとsourceは本文として扱わず、カテゴリまたは拡張メタデータへ分離する。
- 同じ本文を`content`と`summary`へ二重に格納しない。

現在のKoan feed-serverはS3上のXMLを読み、Lambda/API Gatewayのレスポンス本文として返す。
全文を戻すとLambda同期レスポンスの6 MB制限に再度到達する可能性がある。

- [AWS Lambda quotas](https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html)

feed-serverは次の動作へ変更する。

1. `/feeds/*`でBasic認証を検証する。
2. 短時間有効なS3署名付きURLを生成する。
3. XML本文をLambdaから返さず、`302`または`307`でリダイレクトする。
4. HeadRSSがリダイレクト先のETagを使って条件付き取得できることを確認する。
5. クロスオリジンのリダイレクト先へBasic認証ヘッダーが転送されないことをテストする。

### Phase 5: Allフィードによる重複を除去する

Koanでは同じ記事が分類カテゴリとAllの両方へ含まれるため、HeadRSSでは`feed_id`が異なる
別記事として保存される。カテゴリの和が全記事をカバーしていることを確認したうえで、次を行う。

1. Allの記事をURLまたは安定したcanonical IDでカテゴリ記事と照合する。
2. All側のスター、既読・未読override、ユーザーラベルをカテゴリ側へ移す。
3. 移行結果を検証する。
4. HeadRSSでAllの購読を停止する。
5. retention期間後に不要なAll記事をpurgeする。

複数の重複フィードを恒常的に購読する必要が生じた場合は、将来の別変更として
`articles`と`feed_items`へ正規化する。今回の制限対策では、先にAll購読をなくす方が
変更範囲と移行リスクが小さい。

## ロールアウト順序

```text
Phase 0: 計測・復旧手段
  -> Phase 1: 未読集計とpurge改善
  -> Phase 2: R2 dual-read/write
  -> Phase 3: 既存本文の移行
  -> Phase 4: Koanの全文配信を復活
  -> Phase 5: All重複を除去
```

Koanの全文配信を先に復活させると、HeadRSSが再び大きな本文をD1へ保存するため、必ず
R2対応と移行経路を先にデプロイする。

## ロールバック

- R2移行期間中はD1本文を残し、feature flagでD1優先へ戻せるようにする。
- D1本文のNULL化前に、バックフィル件数とhashを検証する。
- Koanの署名付きURLリダイレクトは、従来のLambda本文返却へ個別に戻せるようにする。
- All購読を外す前にユーザー状態を移行し、照合できなかった記事の一覧を保存する。
- スキーマ変更はadditive migrationを基本とし、旧列の削除は監視期間後の別migrationにする。

## 完了条件

- Nikkeiを含む新着記事の全文がRSSクライアントに表示される。
- scoreだけが本文として表示される新着記事がなくなる。
- 6 MBを超えるKoanフィードでもHeadRSSが更新できる。
- 未読数取得のrows readが全記事数ではなく購読数に比例する。
- purgeが1回のWorker invocation内でAPI呼び出し上限に到達しない。
- 90日運用時のD1増加量が、本文ではなくメタデータとユーザー状態を中心とした量になる。
- スター、明示的未読、カーソル上の未読記事がpurgeと移行後も保持される。
- 同じ本文がAllとカテゴリでR2へ重複保存されない。
- R2本文の欠損・取得失敗がログとメトリクスで検出できる。
- 移行期間中はR2障害時にD1本文へフォールバックできる。

## 実装単位

変更は次の単位に分ける。

1. D1 purgeのページング化と未読集計テーブル
2. R2本文port、adapter、dual-read/write
3. 既存本文のバックフィルおよび検証コマンド
4. Koan Atom契約の修正とS3署名付きURLリダイレクト
5. All記事のユーザー状態移行と購読停止

最初に着手するのは、既存のD1使用量を直接下げ、本文移行から独立して検証できる
「purgeのページング化と未読集計」である。

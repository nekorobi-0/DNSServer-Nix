# NixOS LXC 上の CoreDNS

1 台の NixOS LXC で CoreDNS を動かし、同じ IP の UDP／TCP 53 番で権威 DNS とキャッシュ DNS を提供します。`home.arpa.` 以下にはゾーンファイルから権威応答を返します。それ以外の問い合わせは、許可した送信元に限り上流 DNS に転送してキャッシュします。

## 初回セットアップ

1. Proxmox VE で NixOS の x86_64 テンプレートから非特権 LXC を作り、`nesting=1` を有効にします。コンテナの IP とゲートウェイは Proxmox 側で設定します。構成適用前に名前解決が必要な場合は、Proxmox 側でも起動時に使える上流 DNS を指定します。
2. [hosts/dns.nix](hosts/dns.nix) の `cacheClients`、`upstreams` と、[ゾーンファイル](zones/db.home.arpa) の `ns` の IP を環境に合わせます。`upstreams` は CoreDNS の転送先とコンテナ自身の名前解決に使います。現在の構成は LAN `192.168.0.0/24`、コンテナ IP `192.168.0.126` です。ゾーン名を変える場合は `zone`、`zoneFile` とゾーンファイル内の名前を合わせます。レコード更新時は SOA シリアルも増やします。
3. ホスト側のファイアウォールで、DNS を提供するネットワークからの UDP／TCP 53 番を許可します。サンプルの `home.arpa.` なら LAN からのアクセスに絞ります。コンテナからは GitHub と Nix の配布先への HTTPS、上流 DNS への UDP／TCP 53 番を許可します。
4. `pct enter <CTID>` でコンテナに入り、このリポジトリの作業ツリーを配置して初回だけ手動で反映します。既存コンテナに適用する場合は、既存の `system.stateVersion` を引き継ぎます。

   ```sh
   nixos-rebuild switch --flake .#dns \
     --extra-experimental-features 'nix-command flakes' --option sandbox false
   systemctl status coredns
   ```

管理操作は Proxmox のコンソール、または `ssh root@192.168.0.126` で行えます。root の SSH 認証には、GitHub の `nekorobi-0` アカウントから取得した [公開鍵](keys/nekorobi-0.pub) を使います。GitHub で鍵を更新したときは、このファイルも更新して構成を反映します。`dns-deploy` の SSH セッションはデプロイの起動専用です。

LXC 内でビルドできるよう Nix のビルドサンドボックスを既定で外しています。ホスト側の設定でビルドに必要な名前空間を利用できる場合は、`nix.settings.sandbox = true;` に変更できます。[NixOS の Proxmox LXC モジュール](https://github.com/NixOS/nixpkgs/blob/nixos-26.05/nixos/modules/virtualisation/proxmox-lxc.nix)

## GitHub Actions

`main` への push では NixOS 構成をビルドし、ゾーンファイルを検証します。デプロイを有効にすると、検証後に Tailscale GitHub Action が一時ノードを作り、CT の非公開 HTTPS エンドポイントに検証済みのコミット SHA を送ります。

1. CT を tailnet に参加させます。tailnet で MagicDNS と HTTPS を有効にし、CT のデバイスに `tag:dns-deploy` を付けます。[Nix 構成](modules/deploy.nix) が Tailscale Serve を起動し、HTTPS の TCP 443 から CT のループバック上の受信サービスへ転送します。[Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve)

   ```sh
   tailscale up --hostname=dns-deploy --accept-dns=false
   ```

2. Tailscale 側に `tag:dns-ci` と GitHub Actions 用の OIDC フェデレーテッド ID を作成します。発行元を `https://token.actions.githubusercontent.com` に設定し、**Auth Keys → Write** を `tag:dns-ci` に絞ります。このリポジトリで GitHub が発行する Subject は `repo:nekorobi-0@65654766/DNSServer-Nix@1476264838:ref:refs/heads/main` です。`workflow_ref` も `nekorobi-0/DNSServer-Nix/.github/workflows/deploy.yml@refs/heads/main` に絞ります。tailnet のアクセスルールでは `tag:dns-ci` から `tag:dns-deploy` の `tcp:443` に接続できるようにします。`main` への変更は CT で root 権限で反映されるため、`main` を保護します。フォークで使う場合は OIDC の値と [modules/deploy.nix](modules/deploy.nix) の取得先を変更します。[Tailscale GitHub Action の設定](https://tailscale.com/docs/integrations/github/github-action)
3. CT の `/etc/dns-deploy/token` と GitHub Actions の `DNS_DEPLOY_TOKEN` に、同じデプロイ通知用トークンを設定します。CT 側のファイルは root 所有の `0600` にします。設定後、CT で `systemctl start dns-deploy-serve` を実行し、`tailscale serve status --json` の `Foreground` 内で HTTPS のホスト名を確認します。
4. GitHub の **Settings → Secrets and variables → Actions** で以下を設定します。

   | 種別 | 名前 | 値 |
   | --- | --- | --- |
   | Variable | `TS_CLIENT_ID` | Tailscale フェデレーテッド ID の Client ID |
   | Variable | `TS_AUDIENCE` | Tailscale フェデレーテッド ID の Audience |
   | Variable | `DNS_DEPLOY_TAILSCALE_HOST` | Serve が表示する HTTPS のホスト名（ポート番号を除く） |
   | Secret | `DNS_DEPLOY_TOKEN` | CT 側と共通のデプロイ通知用トークン |
   | Variable | `DNS_AUTO_DEPLOY` | `main` への push でビルド成功後にデプロイする場合は `true` |

5. **Actions → Build and deploy DNS → Run workflow** から `main` を選び、`deploy` をオンにすると受信サービスへの通知を確認できます。ビルド検証だけを実行する場合は `deploy` をオフにします。

受信サービスは通知をキューに入れてすぐ `202` を返します。CT は GitHub から `main` を取得し、通知された SHA がその先端と一致するときにビルドと切り替えを行います。連続 push では古い通知をスキップします。切り替えや CoreDNS のヘルスチェック、UDP／TCP の権威 SOA 確認に失敗した場合は、直前の NixOS 世代に戻します。Actions にはキューへの登録結果が表示され、実際の反映結果は CT の `journalctl -u dns-deploy -u dns-deploy-hook` で確認できます。

## DNS の確認

許可した LAN クライアントから以下を実行します。SOA には `aa` フラグが付き、存在しない管理ゾーン内の名前には `NXDOMAIN` が返ります。同じ外部名を続けて問い合わせると、キャッシュされた回答の TTL は残り時間になります。許可 CIDR の外から外部名を問い合わせた場合は `REFUSED` が返ります。

```sh
dig @192.168.0.126 home.arpa. SOA +norecurse
dig @192.168.0.126 home.arpa. SOA +norecurse +tcp
dig @192.168.0.126 missing.home.arpa. A +norecurse
dig @192.168.0.126 example.org. A
```

```sh
journalctl -u coredns -u sshd -u dns-deploy -b
```

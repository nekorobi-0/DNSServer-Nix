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

`main` への push では NixOS 構成をビルドし、ゾーンファイルを検証します。自動デプロイを有効にするには、初回セットアップ後に以下の接続設定を行います。

1. GitHub-hosted runner から LXC の SSH ポートに到達できる経路を用意します。ホスト側で接続を許可します。リポジトリの `main` を保護します。`main` にマージした NixOS 構成がコンテナで root 権限で反映されるためです。フォークに導入する場合は [modules/deploy.nix](modules/deploy.nix) のリポジトリ URL を変更します。[GitHub-hosted runner のプライベートネットワーク接続](https://docs.github.com/en/actions/concepts/runners/private-networking)
2. 手元でデプロイ専用のキーペアを生成します。

   ```bash
   ssh-keygen -t ed25519 -f ~/.ssh/dns-deploy -C github-actions-dns
   ```

   公開鍵 `dns-deploy.pub` をコンテナに転送し、コンソールで登録します。自動実行に使用する秘密鍵のパスフレーズは空にします。

   ```sh
   install -d -m 0755 /etc/ssh/authorized_keys.d
   install -m 0644 dns-deploy.pub /etc/ssh/authorized_keys.d/dns-deploy
   cat /etc/ssh/ssh_host_ed25519_key.pub
   ```

3. GitHub の **Settings → Secrets and variables → Actions** で以下を設定します。

   | 種別 | 名前 | 値 |
   | --- | --- | --- |
   | Secret | `DNS_DEPLOY_HOST` | runner から到達できるホスト名または IP |
   | Secret | `DNS_DEPLOY_KEY` | 生成した秘密鍵 `dns-deploy` の内容 |
   | Secret | `DNS_DEPLOY_KNOWN_HOSTS` | `ホスト名 ssh-ed25519 公開鍵` の 1 行。鍵はコンテナのコンソールで取得したホスト公開鍵を使います。 |
   | Variable | `DNS_DEPLOY_PORT` | 外部から接続する SSH ポート。省略時は `22`。 |
   | Variable | `DNS_AUTO_DEPLOY` | `main` への push でビルド成功後にデプロイする場合は `true`。 |

   22 番以外を使う場合、`known_hosts` のホスト部分は `[ホスト名]:ポート` の形式にします。
4. **Actions → Build and deploy DNS → Run workflow** から `main` を選択し、`deploy` をオンにして手動デプロイを確認します。ビルド検証だけを実行する場合は `deploy` をオフにします。

LXC は実行時点の `main` を取得します。連続 push や古いジョブの再実行で以前のコミットが再適用されるのを防ぐためです。ビルドは LXC 内で行い、ゾーンファイルを `named-checkzone` で検証します。ビルド成功後に構成を切り替え、CoreDNS のヘルスチェックと権威 SOA 応答を UDP／TCP で確認します。切り替えや確認に失敗すると、直前の NixOS 世代に戻します。ワークフローに処理結果が返り、コミットとビルドの詳細は LXC の journal に記録されます。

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

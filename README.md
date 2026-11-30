# sterm (English)

A command that connects to EC2 instances over ssh through AWS Systems Manager (SSM) Session Manager.

```sh
ssh -i ~/.ssh/id_rsa ubuntu@fqdn      # previously
sterm ubuntu@EC2-instance-name        # sterm
```

sterm looks up the instance ID from the EC2 Name tag, then runs ssh using an SSM tunnel (`AWS-StartSSHSession`) as the ProxyCommand.
The instance does not need a public IP or an open inbound port 22.

## Requirements

### Local environment

- bash (works with the bash 3.2 that ships with macOS)
- OpenSSH client
- [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
- [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)

### IAM permissions (connecting side)

- `ec2:DescribeInstances`
- `ssm:StartSession` (for the target instance and `arn:aws:ssm:*:*:document/AWS-StartSSHSession`)
- `ssm:StartSession` (for the target instance and `arn:aws:ssm:*:*:document/AWS-StartPortForwardingSession`, only when using `sproxy`)

### Target instance

- SSM Agent is running and the instance is registered as a Systems Manager managed instance
  (attach `AmazonSSMManagedInstanceCore` or similar to the instance profile)
- The public key used for connecting is registered in `~/.ssh/authorized_keys`
  (SSM only provides the tunnel; ssh authentication is still done with your key as usual)

## Installation

```sh
install -m 755 sterm sproxy /usr/local/bin/
```

On Windows, see [Windows (PowerShell)](#windows-powershell).

## Usage

```
sterm [--profile PROFILE] [--region REGION] [ssh options] [user@]instance-name [command ...]
```

All ssh options can be used as-is.

```sh
sterm ubuntu@web-server
sterm -i ~/.ssh/id_rsa ubuntu@web-server
sterm -L 8080:localhost:80 ubuntu@web-server     # port forwarding
sterm ubuntu@web-server 'df -h'                  # remote command
sterm ubuntu@i-0123456789abcdef0                 # specify the instance ID directly
sterm ubuntu@'web-*'                             # wildcard (pick by number if multiple match)
```

### AWS profile / region

You can specify `--profile` / `--region` before the destination.
Setting the `AWS_PROFILE` / `AWS_REGION` environment variables works the same way.

```sh
sterm --profile prod --region ap-northeast-1 ec2-user@batch-01
AWS_PROFILE=prod sterm ec2-user@batch-01
```

### scp / rsync / sftp

By telling these tools to use sterm instead of ssh, you can also transfer files.

```sh
scp -S sterm ./file.txt ubuntu@web-server:/tmp/
sftp -S sterm ubuntu@web-server
rsync -av -e sterm ./dir/ ubuntu@web-server:/tmp/dir/
```

## Details

- The host part of the destination is searched as an EC2 Name tag, and narrowed down to one `running` instance.
  - If nothing is found or none of the matches are `running`, the candidates are shown and it exits with an error.
  - If multiple instances match and you run it from a terminal, you can pick one by number. Without a terminal (scp, scripts, etc.) it exits with an error, so specify the instance ID directly.
- If an `i-xxxxxxxx` / `mi-xxxxxxxx` style ID is given, it is used as-is without searching.
- The destination host is replaced with the instance ID when passed to ssh.
  As a result, `known_hosts` records entries by instance ID. If you configure `~/.ssh/config`, match by instance ID, e.g. `Host i-*`.
- With `-v`, the mapping between the Name tag and the instance ID is displayed.

The command actually executed looks like this:

```sh
ssh -o 'ProxyCommand=aws ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p' \
    ubuntu@i-0123456789abcdef0
```

## sproxy

Start only the SSM port-forwarding proxy. Target lookup matches sterm: a Name tag, a wildcard, or an instance ID. ssh is not started.

```
sproxy [--profile PROFILE] [--region REGION] [--port PORT] [--local-port PORT] [user@]instance-name[:port]
```

```sh
sproxy web-server                              # 127.0.0.1:2222 -> instance:22
sproxy ubuntu@web-server
sproxy --local-port 2201 ubuntu@web-server
sproxy --port 5432 --local-port 15432 db-01
sproxy i-0123456789abcdef0
sproxy 'web-*'                                 # wildcard (pick by number if multiple match)
```

The process stays in the foreground. Connect from another terminal:

```sh
ssh -p 2222 ubuntu@127.0.0.1
```

`--port` is the port on the instance (default 22). `--local-port` is the local listen port (default 2222 when the remote port is 22, otherwise the same as `--port`). An optional `user@` prefix is printed in the ssh hint only. `i-xxxxxxxx` / `mi-xxxxxxxx` skips the Name tag search. `--profile` / `--region` work the same way as in sterm.

The session uses `AWS-StartPortForwardingSession`, so `ssm:StartSession` is also required for `arn:aws:ssm:*:*:document/AWS-StartPortForwardingSession`. The instance still needs a listening service on the remote port (sshd for port 22); that port does not need to be open to the internet.

## Windows (PowerShell)

`sterm.ps1` and `sproxy.ps1` are the PowerShell versions of sterm and sproxy. They take the same arguments and run on Windows PowerShell 5.1 and PowerShell 7.
In WSL or Git Bash, you can use the bash versions instead.

### Requirements

- The OpenSSH client that comes with Windows (`ssh` must run from PowerShell)
- AWS CLI v2 and the Session Manager plugin, Windows versions

### Installation

```powershell
# Allow running local scripts (once)
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

# Copy the scripts to a folder, e.g. ~\bin
New-Item -ItemType Directory -Force "$HOME\bin" | Out-Null
Copy-Item sterm.ps1, sproxy.ps1 "$HOME\bin\"

# Only if you downloaded them as a ZIP in a browser
Unblock-File "$HOME\bin\sterm.ps1", "$HOME\bin\sproxy.ps1"

# Add ~\bin to your user PATH (once), then open a new terminal
[Environment]::SetEnvironmentVariable('Path', [Environment]::GetEnvironmentVariable('Path', 'User') + ";$HOME\bin", 'User')
```

### Usage

```powershell
sterm ubuntu@web-server
sterm -i ~/.ssh/id_rsa ubuntu@web-server
sterm --profile prod ec2-user@batch-01 uptime
sterm 'ubuntu@web-*'
sproxy --local-port 2201 ubuntu@web-server
```

### Differences from the bash versions

- `scp -S sterm`, `sftp -S sterm` and `rsync -e sterm` do not work, because the Windows tools cannot run a PowerShell script in place of ssh.
  To copy files, keep `sproxy` running and use `scp -P 2222 ./file.txt ubuntu@127.0.0.1:/tmp/` from another terminal.
- The ProxyCommand uses the full path of `aws.exe`, because Windows OpenSSH before 7.9 does not search PATH for it.
- A relative path given to `-i` (`-i key`, `-ikey`) is converted to an absolute path based on the current PowerShell location before it is passed to ssh. PowerShell's `Set-Location` does not change the process directory that ssh inherits, so a relative path would otherwise be resolved from the directory PowerShell was started in. Paths starting with `~` or containing `%` (ssh expands these itself) and absolute paths are passed unchanged.
- PowerShell parses the arguments first. Quote arguments containing characters it treats specially, such as `;`, `#`, `{ }` or `( )`, as you would when running ssh from PowerShell.

---

# sterm (日本語)

AWS Systems Manager (SSM) Session Manager 経由で EC2 インスタンスに ssh 接続するコマンドです。

```sh
ssh -i ~/.ssh/id_rsa ubuntu@fqdn      # これまで
sterm ubuntu@EC2インスタンス名         # sterm
```

EC2 の Name タグからインスタンス ID を引き、SSM のトンネル (`AWS-StartSSHSession`) を ProxyCommand に使って ssh を実行します。
インスタンスにパブリック IP やインバウンドの 22 番ポート開放は不要です。

## 必要なもの

### 手元の環境

- bash (macOS 標準の bash 3.2 で動作します)
- OpenSSH クライアント
- [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
- [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)

### IAM 権限 (接続する側)

- `ec2:DescribeInstances`
- `ssm:StartSession` (対象インスタンスと `arn:aws:ssm:*:*:document/AWS-StartSSHSession` に対して)
- `ssm:StartSession` (対象インスタンスと `arn:aws:ssm:*:*:document/AWS-StartPortForwardingSession` に対して。`sproxy` を使う場合)

### 接続先インスタンス

- SSM Agent が動いていて、Systems Manager のマネージドインスタンスとして登録されていること
  (インスタンスプロファイルに `AmazonSSMManagedInstanceCore` などを付与)
- 接続に使う公開鍵が `~/.ssh/authorized_keys` に登録されていること
  (SSM はトンネルを提供するだけで、ssh の認証は通常どおり鍵で行います)

## インストール

```sh
install -m 755 sterm sproxy /usr/local/bin/
```

Windows の場合は [Windows (PowerShell)](#windows-powershell-1) を参照してください。

## 使い方

```
sterm [--profile PROFILE] [--region REGION] [ssh のオプション] [user@]インスタンス名 [command ...]
```

ssh のオプションはすべてそのまま使えます。

```sh
sterm ubuntu@web-server
sterm -i ~/.ssh/id_rsa ubuntu@web-server
sterm -L 8080:localhost:80 ubuntu@web-server     # ポートフォワード
sterm ubuntu@web-server 'df -h'                  # リモートコマンド
sterm ubuntu@i-0123456789abcdef0                 # インスタンス ID を直接指定
sterm ubuntu@'web-*'                             # ワイルドカード (複数ヒット時は番号で選択)
```

### AWS プロファイル / リージョン

接続先より前に `--profile` / `--region` を指定できます。
環境変数 `AWS_PROFILE` / `AWS_REGION` を設定しても同じです。

```sh
sterm --profile prod --region ap-northeast-1 ec2-user@batch-01
AWS_PROFILE=prod sterm ec2-user@batch-01
```

### scp / rsync / sftp

ssh の代わりに sterm を使わせることで、ファイル転送にも使えます。

```sh
scp -S sterm ./file.txt ubuntu@web-server:/tmp/
sftp -S sterm ubuntu@web-server
rsync -av -e sterm ./dir/ ubuntu@web-server:/tmp/dir/
```

## 動作の詳細

- 接続先のホスト部分を EC2 の Name タグとして検索し、`running` のインスタンスを 1 つに絞ります。
  - 見つからない / `running` のものがない場合は、候補を表示してエラーになります。
  - 複数ヒットした場合、端末からの実行なら番号で選択できます。端末でない場合 (scp・スクリプトなど) はエラーになるので、インスタンス ID を直接指定してください。
- `i-xxxxxxxx` / `mi-xxxxxxxx` 形式が指定された場合は検索せずにそのまま使います。
- ssh には接続先ホストをインスタンス ID に置き換えて渡します。
  そのため `known_hosts` にはインスタンス ID で登録され、`~/.ssh/config` で設定を書く場合は `Host i-*` のようにインスタンス ID でマッチさせてください。
- `-v` を付けると、Name タグとインスタンス ID の対応を表示します。

実際に実行されるのは次のようなコマンドです。

```sh
ssh -o 'ProxyCommand=aws ssm start-session --target %h --document-name AWS-StartSSHSession --parameters portNumber=%p' \
    ubuntu@i-0123456789abcdef0
```

## sproxy

SSM のポートフォワードだけを起動します。接続先の引き方は sterm と同じで、Name タグ、ワイルドカード、インスタンス ID が使えます。ssh 自体は起動しません。

```
sproxy [--profile PROFILE] [--region REGION] [--port PORT] [--local-port PORT] [user@]インスタンス名[:port]
```

```sh
sproxy web-server                              # 127.0.0.1:2222 -> インスタンスの 22 番
sproxy ubuntu@web-server
sproxy --local-port 2201 ubuntu@web-server
sproxy --port 5432 --local-port 15432 db-01
sproxy i-0123456789abcdef0
sproxy 'web-*'                                 # ワイルドカード (複数ヒット時は番号で選択)
```

プロセスはフォアグラウンドのまま残ります。別の端末から接続します。

```sh
ssh -p 2222 ubuntu@127.0.0.1
```

`--port` はインスタンス側のポートです (既定は 22)。`--local-port` は手元で待ち受けるポートです (リモートポートが 22 のときは 2222、それ以外は `--port` と同じ)。`user@` は ssh のヒント表示にだけ使います。`i-xxxxxxxx` / `mi-xxxxxxxx` は Name タグを検索しません。`--profile` / `--region` は sterm と同じです。

セッションは `AWS-StartPortForwardingSession` を使うため、`arn:aws:ssm:*:*:document/AWS-StartPortForwardingSession` に対する `ssm:StartSession` も必要です。インスタンス側では指定したポートでサービスが待ち受けている必要があります (22 番なら sshd)。そのポートをインターネットに公開する必要はありません。

## Windows (PowerShell)

`sterm.ps1` と `sproxy.ps1` は sterm / sproxy の PowerShell 版です。引数は bash 版と同じで、Windows PowerShell 5.1 と PowerShell 7 で動作します。
WSL や Git Bash では、bash 版をそのまま使えます。

### 必要なもの

- Windows に付属の OpenSSH クライアント (PowerShell から `ssh` が実行できること)
- AWS CLI v2 と Session Manager plugin の Windows 版

### インストール

```powershell
# ローカルのスクリプトの実行を許可する (初回のみ)
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

# スクリプトを任意のフォルダ (例: ~\bin) にコピーする
New-Item -ItemType Directory -Force "$HOME\bin" | Out-Null
Copy-Item sterm.ps1, sproxy.ps1 "$HOME\bin\"

# ブラウザから ZIP でダウンロードした場合のみ
Unblock-File "$HOME\bin\sterm.ps1", "$HOME\bin\sproxy.ps1"

# ~\bin をユーザーの PATH に追加する (初回のみ。実行後にターミナルを開き直す)
[Environment]::SetEnvironmentVariable('Path', [Environment]::GetEnvironmentVariable('Path', 'User') + ";$HOME\bin", 'User')
```

### 使い方

```powershell
sterm ubuntu@web-server
sterm -i ~/.ssh/id_rsa ubuntu@web-server
sterm --profile prod ec2-user@batch-01 uptime
sterm 'ubuntu@web-*'
sproxy --local-port 2201 ubuntu@web-server
```

### bash 版との違い

- `scp -S sterm`・`sftp -S sterm`・`rsync -e sterm` は使えません。Windows のこれらのツールは、ssh の代わりに PowerShell スクリプトを起動できないためです。
  ファイルを転送するときは `sproxy` を起動したままにして、別の端末から `scp -P 2222 ./file.txt ubuntu@127.0.0.1:/tmp/` のように実行してください。
- ProxyCommand には `aws.exe` のフルパスを使います。Windows の OpenSSH 7.9 より前は、ProxyCommand のコマンドを PATH から探さないためです。
- `-i` に相対パスを指定した場合 (`-i key`、`-ikey`)、PowerShell の現在の場所を基準に絶対パスへ変換してから ssh に渡します。PowerShell の `Set-Location` は ssh が引き継ぐプロセスのカレントディレクトリを変えないため、変換しないと PowerShell を起動したディレクトリを基準に解決されてしまうためです。`~` で始まるパス、`%` を含むパス (ssh 自身が展開します)、絶対パスはそのまま渡します。
- 引数は先に PowerShell が解釈します。`;`・`#`・`{ }`・`( )` など PowerShell が特別扱いする文字を含む引数は、PowerShell から ssh を実行するときと同じように引用符で囲んでください。

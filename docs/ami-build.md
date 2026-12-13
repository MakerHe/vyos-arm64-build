# VyOS ARM64 AMI

`.github/workflows/build-ami.yml` 把 GitHub Release 里的 ISO 转成 EC2 Graviton 可用的 AMI,发布到 `us-east-1`。

## 触发方式

- `VyOS arm64 build` 在 master 上成功后自动运行,转换最新的 release。
- 手动运行(Actions → VyOS arm64 AMI → Run workflow),可以填 `release_tag` 指定版本。

同名 AMI(`vyos-<tag>-arm64`)已存在时直接跳过。

## 流程

1. 下载 release 里的 `*-generic-arm64.iso`。
2. `scripts/ami/build-raw-image.sh` 生成 4 GiB raw 磁盘镜像。分区布局和 `install image` 一致:BIOS boot、256 MiB EFI、persistence(ext4)。分区、GRUB 配置和 `grub-install` 都在 ISO 自带的 squashfs 里 chroot 执行,用的是镜像自己的 vyos-1x 和 GRUB。
3. 用 [coldsnap](https://github.com/awslabs/coldsnap) 通过 EBS direct API 把 raw 镜像上传成 snapshot,不需要 S3 和 vmimport 角色。
4. `register-image` 注册 AMI:arm64、UEFI、ENA、只允许 IMDSv2。

## 镜像默认配置

| 项目 | 设置 |
|---|---|
| 串口控制台 | `ttyS0` 115200,GRUB、内核和登录都走这个串口(`system console device ttyS0 kernel`) |
| SSH | 端口 22,禁用密码登录 |
| 登录 | cloud-init 把启动实例时选择的 EC2 key pair 加给用户 `vyos` |
| 网络 | cloud-init 根据 EC2 元数据配置 eth0(DHCP);DNS 用 DHCP 下发的 VPC 解析器(`system name-server eth0`) |
| SSM Agent | 开机自启,需要实例有 IAM Role 或开启 Default Host Management |
| 磁盘 | 4 GiB;启动实例时可以加大,cloud-init 用 `growpart`(`cloud-guest-utils`)和 `resize2fs` 在启动时自动扩容 |

镜像里没有写死任何密钥或密码哈希,AMI 可以分享给其他账号。

用户 `vyos` 的默认密码是 `vyos`,只能用于 EC2 Serial Console 登录(SSH 不接受密码)。首次登录后请修改:

```
configure
set system login user vyos authentication plaintext-password '<新密码>'
commit; save
```

也可以在启动实例时通过 user-data 直接配置 VyOS,例如:

```yaml
#cloud-config
vyos_config_commands:
  - set system host-name 'vyos-edge'
  - set system login user vyos authentication plaintext-password '<新密码>'
```

## AWS 一次性设置

1. 在 IAM 里添加 OIDC provider:`token.actions.githubusercontent.com`,audience 填 `sts.amazonaws.com`。
2. 创建角色,信任策略用 `scripts/ami/iam-trust-policy.json`(把 `ACCOUNT_ID` 换成你的账号 ID)。这个策略只允许本仓库 master 分支上的 workflow 使用该角色。
3. 给角色附加 `scripts/ami/iam-policy.json` 作为内联策略。
4. 在 GitHub 仓库 Settings → Secrets and variables → Actions → Variables 里添加 `AWS_AMI_ROLE_ARN`,值是角色 ARN。

用 AWS CLI 的话:

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
aws iam create-open-id-connect-provider \
  --url https://token.actions.githubusercontent.com \
  --client-id-list sts.amazonaws.com
sed "s/ACCOUNT_ID/$ACCOUNT_ID/" scripts/ami/iam-trust-policy.json > /tmp/trust.json
aws iam create-role --role-name vyos-ami-builder \
  --assume-role-policy-document file:///tmp/trust.json
aws iam put-role-policy --role-name vyos-ami-builder \
  --policy-name vyos-ami-builder \
  --policy-document file://scripts/ami/iam-policy.json
gh variable set AWS_AMI_ROLE_ARN \
  --body "arn:aws:iam::$ACCOUNT_ID:role/vyos-ami-builder"
```

## 本地构建

在任意 arm64 Linux(比如 Graviton 实例)上:

```bash
sudo apt-get install -y gdisk
sudo scripts/ami/build-raw-image.sh vyos.iso vyos.raw 4
```

之后可以用 coldsnap 上传,或者 `dd` 到一块挂载的 EBS 卷再创建 snapshot。

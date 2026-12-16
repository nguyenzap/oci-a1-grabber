# OCI Always Free A1 Instance Grabber

This script keeps retrying `oci compute instance launch` until Oracle Cloud has capacity to create your Always Free `VM.Standard.A1.Flex` (ARM) VM.

> **Pay-As-You-Go Warning:** For `VM.Standard.A1.Flex`, Free Tier tenancies are limited to **2 OCPUs and 12 GB RAM total** (1,500 OCPU-hours and 9,000 GB-hours a month), while Pay As You Go tenancies are billed **$0 up to 4 OCPUs and 24 GB RAM** (3,000 OCPU-hours and 18,000 GB-hours a month). Block storage is **200 GB total** across all VMs (including boot volumes). Anything above these limits is billed. Before you start, set a budget alert in the OCI Console under **Billing & Cost Management > Budgets** (Billing > Budgets) so you get notified if any charges ever occur.

## Run on GitHub Actions (laptop can be off)

This is the recommended way to run the grabber 24/7 without keeping your computer on or setting up a separate runner VM.

> **Use a public repository:** GitHub Actions minutes are unlimited on **public** repos (private repos are limited to 2,000 min/month, which a 6-hour retry loop will exhaust quickly). **Repository secrets are encrypted and never visible to anyone in a public repo.**

### 1. Create an OCI API key
In the OCI Console, open **Profile (top-right) > My profile > API keys > Add API key > Generate API key pair**. Download the private key (`.pem` file), then click **Add**. The **Configuration file preview** popup displays your `user`, `fingerprint`, `tenancy`, and `region` values—keep these handy.

### 2. Get a public subnet OCID
In the OCI Console, go to **Networking > Virtual Cloud Networks**. If you do not already have a VCN, click **Start VCN Wizard > Create VCN with Internet Connectivity** and complete the wizard. Open your VCN, go to **Subnets**, and copy the **OCID** of the **public subnet**.

### 3. Generate an SSH key pair
On Windows (Command Prompt):
```cmd
ssh-keygen -t ed25519 -f %USERPROFILE%\.ssh\oracle_a1
```
Keep the private key (`%USERPROFILE%\.ssh\oracle_a1`) safe—you will use it to SSH into your VM once it is created. The `.pub` file is what you upload as a secret below.

### 4. Add repository secrets (and optional variables)
Push this repo to a **public** GitHub repository, then add the following secrets under **Settings > Secrets and variables > Actions > Secrets** (or using the [GitHub CLI](https://cli.github.com/)):

| Secret | Value |
| --- | --- |
| `OCI_USER_OCID` | `user` from the OCI Configuration file preview |
| `OCI_FINGERPRINT` | `fingerprint` from the preview |
| `OCI_TENANCY_OCID` | `tenancy` from the preview |
| `OCI_REGION` | `region` from the preview (e.g. `ap-singapore-1`) |
| `OCI_PRIVATE_KEY` | Full contents of your downloaded `.pem` private key |
| `OCI_SUBNET_ID` | Public subnet OCID from step 2 |
| `SSH_PUBLIC_KEY` | Contents of `%USERPROFILE%\.ssh\oracle_a1.pub` |
| `OCI_IMAGE_ID` | *(Optional)* Override the OS image OCID (auto-detected if omitted: newest Canonical Ubuntu 24.04 aarch64) |
| `NTFY_TOPIC` | *(Optional)* Your [ntfy.sh](https://ntfy.sh) topic name for phone alerts |

Example commands using `gh`:
```cmd
gh secret set OCI_USER_OCID
gh secret set OCI_FINGERPRINT
gh secret set OCI_TENANCY_OCID
gh secret set OCI_REGION
gh secret set OCI_PRIVATE_KEY < path\to\key.pem
gh secret set OCI_SUBNET_ID
gh secret set SSH_PUBLIC_KEY < %USERPROFILE%\.ssh\oracle_a1.pub
gh secret set NTFY_TOPIC
```

**Optional repository variables** (**Settings > Secrets and variables > Actions > Variables**):
- `OCPUS` (default `2`) and `MEMORY_GB` (default `12`) — the Always Free maximum. The scripts refuse anything larger.
- `BOOT_GB` (default `50`).

### 5. Start the workflow
Open the **Actions** tab in GitHub, select **Grab Oracle A1 instance**, and click **Run workflow**.
- Each run retries for up to 5 hours 45 minutes, then exits cleanly so the next scheduled run (every 6 hours) picks up automatically.
- Once the VM is created (or detected as already existing), the workflow **disables itself automatically**.
- If a real error occurs (such as bad credentials or an invalid OCID), the run fails and GitHub emails you.

---

## Alternative: Run on an OCI Micro VM

### 1. Create a small runner VM (`VM.Standard.E2.1.Micro`)
In the OCI Console, create an Always Free **VM.Standard.E2.1.Micro** instance running **Ubuntu** (x86). Running the script on this free micro VM lets it retry 24/7 with your laptop turned off.
*(Note: its default boot volume uses ~47–50 GB of your 200 GB Always Free storage quota, so keep `BOOT_GB` on your A1 VM at `150` or less—e.g. the default `50`—if you keep both VMs.)*

### 2. Install and configure the OCI CLI on the micro VM
SSH into your micro VM and install the OCI CLI:
```bash
bash -c "$(curl -L https://raw.githubusercontent.com/oracle/oci-cli/master/scripts/install/install.sh)"
```
Restart your shell (or run `exec -l $SHELL`), then run:
```bash
oci setup config
```
Follow the prompts (use your Tenancy OCID, User OCID, region, and let it generate an API key pair). Then copy the generated public key (`~/.oci/oci_api_key_public.pem`) and upload it in the OCI Console under **Profile (top-right) > My profile > API keys > Add API key**.

### 3. Create a VCN with a public subnet (if you don't have one)
In the OCI Console, go to **Networking > Virtual Cloud Networks**. If you don't already have a VCN with a public subnet, click **Start VCN Wizard > Create VCN with Internet Connectivity** and complete the wizard.

### 4. Copy the files and configure `config.env`
Copy `create-instance.sh` and `config.env.example` to your micro VM, then:
```bash
cp config.env.example config.env
nano config.env
chmod +x create-instance.sh
```
Fill in `COMPARTMENT_ID`, `SUBNET_ID`, and `SSH_PUBKEY_FILE` (`IMAGE_ID` is optional and auto-detected as the newest Canonical Ubuntu 24.04 aarch64 image if left empty). Comments in `config.env.example` show where to find each value in the Console.

### 5. Run the script in the background
Using `nohup`:
```bash
nohup ./create-instance.sh >/dev/null 2>&1 &
```
Or inside `tmux` (`tmux new -s oci`, run `./create-instance.sh`, detach with `Ctrl+B` then `D`).

Watch the log anytime with:
```bash
tail -f create-instance.log
```

### 6. Optional: Phone notifications with ntfy
Install the **ntfy** app on your phone (or open `https://ntfy.sh` in a browser), subscribe to a private/unguessable topic name (e.g. `my-oci-a1-98765`), and set `NTFY_TOPIC="my-oci-a1-98765"` in `config.env`. The script will ping you as soon as the VM is created or if a fatal error occurs.

### 7. Clean up once the A1 VM is created
The script exits automatically once the A1 VM is created (or if it already exists). You can verify the new VM in **Compute > Instances**, stop the script if it's still running (`pkill -f create-instance.sh`), and terminate the `E2.1.Micro` runner VM if you no longer need it.

## Resizing an existing VM (shrinking or growing)

Free Tier tenancies are billed above 2 OCPU / 12 GB (1,500 OCPU-h / 9,000 GB-h), while Pay As You Go tenancies get up to 4 OCPU / 24 GB (3,000 OCPU-h / 18,000 GB-h) at $0. Resizing in the Console often fails with "Out of host capacity". `resize-instance.sh` retries the resize until Oracle accepts it, then the VM reboots.

- **GitHub Actions:** the **Resize Oracle A1 instance to Always Free size** workflow (`resize-a1.yml`) uses the same `OCI_*` secrets as the grabber (no subnet or SSH key needed), defaults to 2 OCPU / 12 GB, and can also grow a VM to 4 OCPU / 24 GB on Pay As You Go via repository variables `OCPUS` and `MEMORY_GB`. It finds the VM by `DISPLAY_NAME` (default `oracle-free-a1`), or set an `OCI_INSTANCE_ID` secret. Run it from the Actions tab; it reruns every 6 hours and disables itself once the resize is done.
- **Locally:** set `COMPARTMENT_ID` (or `INSTANCE_ID`) in `config.env` (and optionally `OCPUS` / `MEMORY_GB`, up to `4` / `24` for Pay As You Go) and run `bash resize-instance.sh`.

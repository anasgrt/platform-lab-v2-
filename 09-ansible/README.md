# 09-ansible — TeamCity Project Automation

Ansible playbook that fully automates TeamCity's first-time setup and project configuration.

## What it does

| Step | Action |
|------|--------|
| 1 | Initializes a local Git repo at `/opt/sample-app` on the TeamCity VM |
| 2 | Waits for TeamCity server to be ready |
| 3 | Retrieves the super-user token from server logs |
| 4 | Accepts the license agreement |
| 5 | Creates an admin user (`admin / SuperAdmin@123`) |
| 6 | Authorizes the connected build agent |
| 7 | Creates the "Claims Processor" project |
| 8 | Creates a VCS root pointing to the local Git repo |
| 9 | Enables Versioned Settings (Kotlin DSL) — TeamCity reads `.teamcity/settings.kts` |

After this, TeamCity automatically creates the 6 build configurations from the Kotlin DSL.

## Prerequisites

```bash
# Install Ansible on your Mac
brew install ansible
```

The VMs must be running (`vagrant up` completed).

## Usage

```bash
cd 09-ansible
ansible-playbook -i inventory.ini playbooks/setup-teamcity-project.yaml
```

## Configuration

Edit [`group_vars/all.yaml`](group_vars/all.yaml) to customize:

| Variable | Default | Description |
|----------|---------|-------------|
| `teamcity_url` | `http://192.168.56.30:8111` | TeamCity server URL |
| `teamcity_admin_user` | `admin` | Admin username to create |
| `teamcity_admin_password` | `SuperAdmin@123` | Admin password |
| `project_name` | `Claims Processor` | Project display name |
| `sample_app_path` | `/opt/sample-app` | Path to sample app on VM |

## Structure

```
09-ansible/
├── inventory.ini                           # VM connection details
├── group_vars/
│   └── all.yaml                            # Configurable variables
├── playbooks/
│   └── setup-teamcity-project.yaml         # Main playbook
└── README.md
```

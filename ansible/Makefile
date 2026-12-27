.PHONY: default os-upgrade init-virtualenv init-ansible configure-docker configure-iptables configure-openbao-backup configure-matomo-backup configure-pangolin-backup configure-backup

RESTIC_SECRETS_FILE ?= $(HOME)/.secrets/backups/restic-ansible-vars.yml

init: init-ansible

init-virtualenv:
	uv sync

init-ansible: init-virtualenv
	uv run ansible-galaxy install -r requirements.yml -p roles/

os-upgrade:
	uv run ansible-playbook upgrade-os-packages.yml

configure-iptables:
	uv run ansible-playbook configure-iptables.yml

configure-docker:
	uv run ansible-playbook configure_docker.yml

configure-openbao-backup:
	uv run ansible-playbook configure-openbao-backup.yml

configure-matomo-backup:
	uv run ansible-playbook configure-matomo-backup.yml

configure-pangolin-backup:
	uv run ansible-playbook configure-pangolin-backup.yml

configure-backup:
	uv run ansible-playbook configure-backup.yml -e @$(RESTIC_SECRETS_FILE)
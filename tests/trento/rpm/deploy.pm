# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-FileCopyrightText: SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Deploy Trento Server and Agent from RPM packages with ansible-trento, using TLS
# Packages: ansible-trento
# Maintainer: Trento team <trento-developers@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use trento;
use trento::rpm;

sub run {
    select_serial_terminal;

    trento_rpm_install_ansible_trento();
    trento_rpm_setup_tls();
    my $ansible_env = trento_rpm_prepare_ansible();
    trento_rpm_run_playbook(
        admin_user => trento_admin_user(),
        admin_password => trento_admin_password(),
        ansible_env => $ansible_env);
}

sub post_fail_hook {
    my ($self) = @_;
    select_serial_terminal;
    record_info('Services', script_output('systemctl list-units "trento-*" nginx postgresql rabbitmq-server --no-pager', proceed_on_failure => 1));
    script_run('journalctl --no-pager -u "trento-*" -u nginx -n 300 > /tmp/trento-journal.log 2>&1');
    upload_logs('/tmp/trento-journal.log', failok => 1);
    $self->SUPER::post_fail_hook;
}

sub test_flags {
    return {fatal => 1};
}

1;

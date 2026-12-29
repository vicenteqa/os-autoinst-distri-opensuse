# SUSE's openQA tests
#
# SPDX-FileCopyrightText: SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Helper functions for the Trento RPM tests
# Maintainer: Trento team <trento-developers@suse.com>

package trento::rpm;

use strict;
use warnings;
use base 'Exporter';
use Exporter;
use testapi;
use utils qw(zypper_call file_content_replace random_string script_retry);
use package_utils 'install_package';
use version_utils qw(is_sle);
use Carp qw(croak);

=head1 SYNOPSIS

Library with helpers to deploy and validate Trento from RPM packages,
using the repositories of a maintenance incident.

=cut

our @EXPORT = qw(
  trento_rpm_install_ansible_trento
  trento_rpm_setup_tls
  trento_rpm_prepare_ansible
  trento_rpm_run_playbook
  trento_rpm_prepare_e2e
  trento_rpm_setup_cypress
  trento_rpm_run_cypress
);

use constant TLS_DIR => '/root/trento-tls';
use constant INVENTORY => '/root/trento-inventory.yml';
use constant PLAYBOOK_LOG => '/var/log/trento-ansible-playbook.log';
use constant WEB_URL => 'https://localhost';
use constant WEB_DIR => '/root/trento-web';
use constant NODE_DIR => '/opt/node';
use constant JUNIT_DIR => '/tmp/cypress-junit';
use constant CHROME_DIR => '/opt/chrome';
use constant DEFAULT_CHROME_VERSION => '158.0.8127.91';
use constant PHOTOFINISH_BIN => '/usr/local/bin/photofinish';
use constant WEB_REPO => 'https://github.com/trento-project/web.git';

=head2 trento_rpm_install_ansible_trento

    trento_rpm_install_ansible_trento();

Install ansible-trento. The package comes from the incident when the incident
includes it, and from the released repositories otherwise.
When C<TRENTO_ROLLING_REPO> is set, it is the URL of a C<.repo> file of the OBS
rolling repository. The repository is added with priority 1, so the Trento
packages come from it.

=cut

sub trento_rpm_install_ansible_trento {
    if (my $repo_url = get_var('TRENTO_ROLLING_REPO')) {
        zypper_call("--gpg-auto-import-keys ar $repo_url");
        zypper_call('mr --priority 1 devel_sap_trento_factory');
        zypper_call('--gpg-auto-import-keys ref');
    }
    install_package('ansible-trento', timeout => 600);
    record_info('ansible-trento', script_output('rpm -q ansible-trento'));
}

=head2 trento_rpm_setup_tls

    trento_rpm_setup_tls();

Create a test CA and a server certificate signed by it, valid for
C<localhost> and C<127.0.0.1>, in F</root/trento-tls>. The CA is added to the
system trust store, so clients can verify the certificate without C<-k>.

=cut

sub trento_rpm_setup_tls {
    my $dir = TLS_DIR;

    assert_script_run("mkdir -p $dir");
    assert_script_run(join(' ', 'openssl req -x509 -newkey rsa:2048 -nodes -days 2',
            qq{-subj "/CN=Trento test CA" -keyout $dir/ca.key -out $dir/ca.crt}));
    assert_script_run(join(' ', 'openssl req -newkey rsa:2048 -nodes',
            qq{-subj "/CN=localhost" -keyout $dir/server.key -out $dir/server.csr}));
    assert_script_run(qq{echo "subjectAltName=DNS:localhost,IP:127.0.0.1" > $dir/san.cnf});
    assert_script_run(join(' ', "openssl x509 -req -days 2 -in $dir/server.csr",
            "-CA $dir/ca.crt -CAkey $dir/ca.key -CAcreateserial",
            "-extfile $dir/san.cnf -out $dir/server.crt"));
    assert_script_run("cp $dir/ca.crt /etc/pki/trust/anchors/trento-test-ca.crt");
    assert_script_run('update-ca-certificates');
    assert_script_run("openssl verify -CAfile $dir/ca.crt $dir/server.crt");
}

=head2 trento_rpm_prepare_ansible

    my $env = trento_rpm_prepare_ansible();

Return the shell prefix needed to run C<ansible-playbook> with an Ansible
version that C<ansible-trento> supports.
SLE 15 SP5 ships an older Ansible, so a Python 3.11 virtual environment with
Ansible 9 is created. The returned prefix activates it and points Ansible to
the collections and roles installed by the RPM.
The prefix is empty for the other versions.

=cut

sub trento_rpm_prepare_ansible {
    return '' unless is_sle('=15-SP5');

    my $venv = '/root/ansible-venv';
    install_package('python311', timeout => 600);
    assert_script_run("python3.11 -m venv $venv");
    script_retry(qq{$venv/bin/pip install "ansible==9.*"}, timeout => 600, retry => 3, delay => 30);
    return join(' ', "source $venv/bin/activate &&",
        'ANSIBLE_COLLECTIONS_PATH=/usr/share/ansible/collections',
        'ANSIBLE_ROLES_PATH=/usr/share/ansible/roles');
}

=head2 trento_rpm_run_playbook

    trento_rpm_run_playbook(admin_user => $user, admin_password => $password, ansible_env => $env);

Deploy Trento Server and Agent on the SUT with the C<suse.trento.site>
playbook of ansible-trento, using the certificates from
C<trento_rpm_setup_tls>.
The inventory is created from F<data/trento/rpm/inventory.yml>.
C<admin_user> and C<admin_password> are mandatory. Take them from
C<trento_admin_user> and C<trento_admin_password> of L<trento>, which validate
them for shell, sed and YAML.
C<ansible_env> is the prefix returned by C<trento_rpm_prepare_ansible>.
The playbook output is uploaded as a log file.

=cut

sub trento_rpm_run_playbook {
    my (%args) = @_;
    foreach (qw(admin_user admin_password)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{ansible_env} //= '';

    assert_script_run('curl -f -o ' . INVENTORY . ' ' . data_url('trento/rpm/inventory.yml'));
    file_content_replace(INVENTORY,
        '\$\{ADMIN_USER\}' => $args{admin_user},
        '\$\{ADMIN_PASSWORD\}' => $args{admin_password},
        '\$\{SERVICES_PASSWORD\}' => random_string(undef, 16),
        '\$\{TLS_DIR\}' => TLS_DIR,
        '\$\{PYTHON_INTERPRETER\}' => is_sle('=15-SP5') ? '/usr/bin/python3' : 'auto');

    my $cmd = join(' ', $args{ansible_env}, 'ansible-playbook -i', INVENTORY,
        'suse.trento.site >', PLAYBOOK_LOG, '2>&1');
    my $ret = script_run($cmd, timeout => 1800);
    upload_logs(PLAYBOOK_LOG, failok => 1);
    # Show the installed versions and their source repository, to check the incident packages are used
    record_info('Trento packages', script_output('rpm -qa --qf "%{NAME}-%{VERSION}-%{RELEASE} (%{VENDOR})\n" "trento-*" ansible-trento | sort', proceed_on_failure => 1));
    record_info('Trento repos', script_output('zypper -n search -s -x trento-web trento-wanda trento-agent', proceed_on_failure => 1));
    die 'The suse.trento.site playbook failed' if $ret;
}

=head2 trento_rpm_prepare_e2e

    trento_rpm_prepare_e2e(admin_user => $user, admin_password => $password);

Prepare the SUT for the end-to-end tests: stop the Trento agent, remove its
host from Trento Web, raise the PostgreSQL C<max_connections> to 200 and
restart PostgreSQL, Trento Web and Trento Wanda.
The agent is removed because the tests load their own hosts with photofinish.
C<admin_user> and C<admin_password> are mandatory. Take them from
C<trento_admin_user> and C<trento_admin_password> of L<trento>.
The test dies if the login returns no access token or the host list cannot be
read. The host removal is retried until the agent heartbeat expires.

=cut

sub trento_rpm_prepare_e2e {
    my (%args) = @_;
    foreach (qw(admin_user admin_password)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    my $url = WEB_URL;

    install_package('jq', timeout => 600);
    assert_script_run('systemctl stop trento-agent');

    # curl writes to files instead of a pipe to jq, so a curl failure is not hidden by the exit code of jq
    script_retry(join(' ', "curl -sSf -o /tmp/trento-session.json -X POST $url/api/session",
            q{-H 'Content-Type: application/json'},
            qq{-d '{"username":"$args{admin_user}","password":"$args{admin_password}"}'}),
        retry => 5, delay => 10, timeout => 30);
    my $token = script_output(q{jq -r '.access_token // empty' /tmp/trento-session.json});
    die 'The Trento Web login returned no access token' unless $token;
    assert_script_run(qq{curl -sSf -o /tmp/trento-hosts.json $url/api/v1/hosts -H 'Authorization: Bearer $token'});
    my $host_id = script_output(q{jq -r '.[0].id // empty' /tmp/trento-hosts.json});
    record_info('Agent host', 'No host registered in Trento Web, nothing to remove') unless $host_id;
    if ($host_id) {
        # The API answers 422 until the heartbeat of the stopped agent expires
        script_retry(q{test "$(curl -s -o /dev/null -w '%{http_code}' -X DELETE }
              . qq{$url/api/v1/hosts/$host_id -H 'Authorization: Bearer $token')" = 204},
            retry => 15, delay => 10, timeout => 60);
    }

    assert_script_run(q{sudo -u postgres psql -v ON_ERROR_STOP=1 -c "ALTER SYSTEM SET max_connections = 200"});
    assert_script_run('systemctl restart postgresql');
    assert_script_run('systemctl restart trento-web trento-wanda');
    script_retry("curl -fsS $url/api/readyz", retry => 15, delay => 10, timeout => 60);
}

=head2 _web_tag_for_installed_version

    my $tag = _web_tag_for_installed_version($repo_url);

Return the tag of the remote Git repository C<$repo_url> that matches the
version of the installed C<trento-web> package, as C<1.2.3> or C<v1.2.3>.
Any C<+> or C<~> suffix of the package version is ignored.
The test dies when no tag matches.

=cut

sub _web_tag_for_installed_version {
    my ($repo) = @_;
    croak 'Missing mandatory repo argument' unless $repo;
    my $version = script_output(q{rpm -q --qf '%{VERSION}' trento-web});
    $version =~ s/[+~].*//;
    script_retry("git ls-remote --tags --refs $repo > /tmp/trento-web-tags", timeout => 60, retry => 3, delay => 30);
    my $tag = script_output(qq{sed 's|.*refs/tags/||' /tmp/trento-web-tags | grep -Fx -e '$version' -e 'v$version' | head -n 1}, proceed_on_failure => 1);
    die "No tag of $repo matches the installed trento-web version $version, set TRENTO_WEB_REF" unless $tag;
    return $tag;
}

=head2 trento_rpm_setup_cypress

    trento_rpm_setup_cypress();

Install what the Trento Web Cypress tests need: system libraries for the
browser, Chrome for Testing, Node.js, photofinish, and the test sources of
C<trento-project/web>.
The tests come from the tag of C<trento-project/web> that matches the version
of the installed C<trento-web> package, or from the Git ref in the
C<TRENTO_WEB_REF> setting when it is set.
Node.js has the version of F<.tool-versions> in that ref, and photofinish the
version that the CI of that ref pins in F<.github/workflows/ci.yaml>.
Chrome for Testing has the version of C<TRENTO_CHROME_VERSION>, or the one of
F<test/e2e/.chrome-version> in that ref, or C<158.0.8127.91> when the ref has no such file.
The test CA is added to the NSS database that the browser uses.
The downloads and the C<npm ci> commands are retried.

=cut

sub trento_rpm_setup_cypress {
    my $web_repo = WEB_REPO;
    my $web_dir = WEB_DIR;
    my $node_dir = NODE_DIR;

    install_package('git-core xz tar unzip xauth xorg-x11-server-Xvfb mozilla-nss-tools libgtk-3-0 libnotify4 libXss1 libXtst6 libgbm1 libasound2 mozilla-nss libatk-1_0-0 libatk-bridge-2_0-0 libcups2 libxkbcommon0 libdrm2 dejavu-fonts', timeout => 600);

    my $web_ref = get_var('TRENTO_WEB_REF') || _web_tag_for_installed_version($web_repo);
    die 'TRENTO_WEB_REF must only contain letters, digits, ".", "_", "/" and "-"' unless $web_ref =~ m{^[A-Za-z0-9._/-]+$};

    # bash -c, so the timeout of script_retry covers both commands, and a retry starts from an empty directory
    script_retry(join(' ', "bash -c 'rm -rf $web_dir && git clone --depth 1 --filter=blob:none --sparse",
            "--branch $web_ref $web_repo $web_dir'"), timeout => 300, retry => 3, delay => 30);
    assert_script_run("git -C $web_dir sparse-checkout set --no-cone /assets/ /test/e2e/ /test/fixtures/ /.photofinish.toml /.tool-versions /.github/workflows/ci.yaml");

    my $photofinish_version = script_output(qq{sed -n 's/^ *PHOTOFINISH_VERSION: *"\\(v[0-9.]*\\)".*/\\1/p' $web_dir/.github/workflows/ci.yaml | head -n 1});
    die "PHOTOFINISH_VERSION not found in the CI workflow of $web_ref" unless $photofinish_version;
    record_info('Trento web tests', "Tests taken from the ref $web_ref of $web_repo, photofinish $photofinish_version");
    my $node_version = script_output(qq{awk '/^nodejs/ {print \$2}' $web_dir/.tool-versions});
    assert_script_run("mkdir -p $node_dir");
    script_retry(join(' ', "curl -fsSL https://nodejs.org/dist/v$node_version/node-v$node_version-linux-x64.tar.xz",
            "| tar -xJ --strip-components=1 -C $node_dir"), timeout => 300, retry => 3, delay => 30);

    my $chrome_version = get_var('TRENTO_CHROME_VERSION');
    my $chrome_file = "$web_dir/test/e2e/.chrome-version";
    $chrome_version //= script_run("test -f $chrome_file") ? DEFAULT_CHROME_VERSION : script_output("tr -d '[:space:]' < $chrome_file");
    my $chrome_dir = CHROME_DIR;
    script_retry("curl -fsSL -o /tmp/chrome.zip https://storage.googleapis.com/chrome-for-testing-public/$chrome_version/linux64/chrome-linux64.zip",
        timeout => 300, retry => 3, delay => 30);
    assert_script_run("unzip -q -o /tmp/chrome.zip -d $chrome_dir && rm /tmp/chrome.zip");
    assert_script_run("$chrome_dir/chrome-linux64/chrome --version");

    script_retry(join(' ', "curl -fsSL https://github.com/vicenteqa/photofinish/releases/download/v1.5.0-musl-test/photofinish_linux_x86_64.tar.gz",
            '| tar -xz -C /usr/local/bin'), timeout => 120, retry => 3, delay => 30);
    assert_script_run('photofinish --help > /dev/null');

    assert_script_run('mkdir -p ~/.pki/nssdb');
    assert_script_run('certutil -d sql:$HOME/.pki/nssdb -N --empty-password');
    assert_script_run('certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n trento-test-ca -i ' . TLS_DIR . '/ca.crt');

    # The tests import code from assets/js/lib, which needs the dependencies of assets
    script_retry("bash -c 'export PATH=$node_dir/bin:\$PATH; cd $web_dir/assets && npm ci'", timeout => 900, retry => 3, delay => 30);
    script_retry("bash -c 'export PATH=$node_dir/bin:\$PATH; cd $web_dir/test/e2e && npm ci'", timeout => 900, retry => 3, delay => 30);
}

=head2 trento_rpm_run_cypress

    trento_rpm_run_cypress(admin_user => $user, admin_password => $password, spec => $spec);

Run the Cypress tests prepared by C<trento_rpm_setup_cypress> against the
Trento Web of the SUT.
C<admin_user> and C<admin_password> are mandatory. Take them from
C<trento_admin_user> and C<trento_admin_password> of L<trento>.
C<spec> is an optional Cypress spec pattern relative to F<test/e2e>, without
single quotes. All the tests run when it is empty.
C<expose> is an optional string with more comma-separated values for the
Cypress C<--expose> option.
The JUnit XML reports are uploaded, and the screenshots of failed tests are
uploaded as an archive.

=cut

sub trento_rpm_run_cypress {
    my (%args) = @_;
    foreach (qw(admin_user admin_password)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{spec} //= '';
    $args{expose} //= '';
    croak 'The spec argument must not contain single quotes' if $args{spec} =~ /'/;
    my $dir = WEB_DIR . '/test/e2e';

    my $expose = join(',', 'wanda_mode=prod', 'web_mode=prod', 'photofinish_binary=' . PHOTOFINISH_BIN, $args{expose} || ());
    my $cmd = join(' ', 'export PATH=' . NODE_DIR . '/bin:$PATH;',
        "cd $dir &&",
        'NODE_EXTRA_CA_CERTS=' . TLS_DIR . '/ca.crt',
        'TZ=UTC',
        'cypress_video=false',
        "CYPRESS_login_user=$args{admin_user}",
        "CYPRESS_login_password='$args{admin_password}'",
        'timeout -k 30 2700 npx cypress run',
        '--browser ' . CHROME_DIR . '/chrome-linux64/chrome',
        '--reporter junit --reporter-options mochaFile=' . JUNIT_DIR . '/[hash].xml',
        '--config baseUrl=' . WEB_URL . ',retries=2',
        "--expose $expose",
        ($args{spec} ? "--spec '$args{spec}'" : ()),
        '> /var/log/trento-cypress.log 2>&1');
    # The password is not hidden: script_run types it in the serial terminal anyway.
    # It is only valid on the SUT of this job.
    record_info('Cypress command', $cmd);
    my $ret = script_run($cmd, timeout => 3600);
    upload_logs('/var/log/trento-cypress.log', failok => 1);
    my $junit_dir = JUNIT_DIR;
    if (script_run("test -d $junit_dir") == 0) {
        upload_logs($_, failok => 1) for split /\n/, script_output("ls -1 $junit_dir/*.xml");
    }
    if (script_run("test -d $dir/cypress/screenshots") == 0) {
        assert_script_run("tar -czf /tmp/cypress-screenshots.tar.gz -C $dir/cypress screenshots");
        upload_logs('/tmp/cypress-screenshots.tar.gz', failok => 1);
    }
    die 'The Cypress tests failed' if $ret;
}

1;

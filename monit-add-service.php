<?php
require_once 'script/load_phalcon.php';
use OPNsense\Core\Config;
use OPNsense\Monit\Monit;
$m = new Monit();
$test = null;
foreach ($m->test->iterateItems() as $uuid => $t) {
    if ((string)$t->name == 'NonZeroStatus') { $test = $uuid; echo "test NonZeroStatus: {$t->condition} -> {$t->action}\n"; }
}
if ($test === null) { echo "ERR: NonZeroStatus test not found\n"; exit(1); }
foreach ($m->service->iterateItems() as $s) {
    if ((string)$s->name == 'carp_wan_health') { echo "already present, nothing changed\n"; exit(0); }
}
$s = $m->service->Add();
$s->enabled = '1';
$s->name = 'carp_wan_health';
$s->type = 'custom';
$s->path = '/usr/local/sbin/carp_wan_health.sh';
$s->timeout = '60';
$s->tests = $test;
$m->general->interval = '30';
$msgs = $m->performValidation();
foreach ($msgs as $msg) { echo "VALIDATION: " . $msg->getField() . ": " . $msg->getMessage() . "\n"; }
if (count($msgs) > 0) { exit(1); }
$m->serializeToConfig();
Config::getInstance()->save();
echo "saved\n";

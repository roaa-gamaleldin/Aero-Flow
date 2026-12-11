#!/bin/sh
apt-get update -qq && apt-get install -y -qq gcc libkrb5-dev libsasl2-dev > /dev/null
pip install -q dbt-hive==1.7.0
dbt build "$@"

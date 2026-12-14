default:
    @just --list

check:
    lua -e "package.path='lua/?.lua;tests/?.lua;'..package.path; print('lua ok')"

test:
    lua tests/spec.lua
    lua tests/plugin_spec.lua

lint:
    luac -p plugin/*.lua lua/*.lua

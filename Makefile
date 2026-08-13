# =============================================================================
# Makefile — DGX Spark 四机 TP4 部署发布包
# 统一透传 dgxspark-cli.sh 同名子命令；make 默认输出 help
# 用法：make [help|status|check|install|start|stop|rollback|verify|package]
# 注意：写操作（install/start/stop/rollback）仍须在 CLI 层加 --yes 才执行，
#       Makefile 仅透传子命令名，保持 dry-run 默认语义（如需传参请直接调 CLI）。
# =============================================================================

SHELL := /bin/bash
CLI   := dgxspark-cli.sh

.PHONY: help status check install start stop rollback verify package

.DEFAULT_GOAL := help

help:
	@bash $(CLI) help

status:
	@bash $(CLI) status

check:
	@bash $(CLI) check

install:
	@bash $(CLI) install

start:
	@bash $(CLI) start

stop:
	@bash $(CLI) stop

rollback:
	@bash $(CLI) rollback

verify:
	@bash $(CLI) verify

package:
	@bash $(CLI) package

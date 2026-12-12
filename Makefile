-include Makefile.local

.PHONY: dev check deploy dry-run restart status logs reset-state

dev:
	morbo -l http://127.0.0.1:3000 app.pl

check:
	perl -c app.pl

dry-run: check
	rsync -avzn --delete --exclude="app.conf" --exclude="countdown_state.json" --exclude=".git/" --exclude=".gitignore" --exclude="*.swp" --exclude="Makefile*" ./ $(DEPLOY_HOST):$(APP_DIR)/

deploy: check
	rsync -avz --delete --exclude="app.conf" --exclude="countdown_state.json" --exclude=".git/" --exclude=".gitignore" --exclude="*.swp" --exclude="Makefile*" ./ $(DEPLOY_HOST):$(APP_DIR)/
	ssh $(ADMIN_HOST) "sudo systemctl restart $(SERVICE) && systemctl is-active $(SERVICE)"
	@sleep 1 && curl -sI $(LIVE_URL) | head -n 5

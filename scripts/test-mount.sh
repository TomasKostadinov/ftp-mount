#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
cd "$repo_dir"
mkdir -p .context

xcrun swiftc \
  -target arm64-apple-macos27.0 \
  FTPMount/FTPConnection.swift \
  FTPMount/ProcessRunner.swift \
  FTPMount/FTPClient.swift \
  FTPMount/FTPCommandLog.swift \
  FTPMount/RemoteClient.swift \
  FTPMount/RemoteTreeIndexer.swift \
  FTPMount/TransferRecord.swift \
  FTPMount/TransferHistoryStore.swift \
  FTPMount/TransferNotificationDecision.swift \
  FTPMount/FTPSyncEngine.swift \
  FTPMount/KeychainStore.swift \
  FTPMount/TransferNotifier.swift \
  FTPMount/MountController.swift \
  Tests/MountIntegration/MountIntegration.swift \
  -o .context/mount-integration-test

RUN_MOUNT_TESTS=1 .context/mount-integration-test

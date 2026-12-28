# FTP Mount app flow

## Find and connect to a server

The sidebar lists saved servers and their connection status. Use **Add Server** or import FileZilla XML, then select a server. Connection testing lives in the server editor. Use **Test & Save** when adding a server or editing its settings. A connection error appears in the editor so the details can be corrected.

The toolbar shows the selected server and its status on the left, **Overview**, **Transfers**, and **Logs** in the center, and connection actions on the right. In a narrow window, the same three destinations appear in a section menu.

- Use **Connect** to make a disconnected server available in Finder.
- Use **Cancel Connection** or press Escape while a connection is pending.
- Use **Show in Finder** to open a connected location. Browse and perform file operations in Finder.
- Use **Eject from Finder** to remove the location. The saved server can be connected again with a fresh cache. If macOS recovers unsynced files, the app shows the recovery path.

## Server tabs

| Tab | Owns | What users can do |
| --- | --- | --- |
| **Overview** | Connection status and configuration | Review the endpoint, remote folder, Finder location, access mode, refresh interval, timeouts, and connection errors. |
| **Transfers** | All file-operation activity for the selected server | Review active and retrying operations alongside successful, failed, and cancelled operations. Expand **Attempt details** on a row to read its attempt history. Clear transfer history here. |
| **Logs** | FTP, FTPS, and SFTP command history for the selected server | Filter by command or result, search sent and received text, and select a row to inspect the command, reply, and listing output. Clear command history here. |

Keep a single **Transfers** destination. Add file-operation details to its rows. **Logs** opens directly to the command list and inspector. A transfer can produce multiple protocol commands, and each command belongs in **Logs**.

## Navigation regression check

With one active transfer, one completed transfer, and one recorded listing command, open **Transfers** and verify that both transfers appear and their attempt details can be expanded. Open **Logs** and verify that the command list and inspector are immediately visible and the tab has no transfer view. Repeat with the window narrowed enough to use the toolbar section menu.

Select a disconnected server and verify that **Connect** is the connection action in the main toolbar. Open **Add Server** or **Edit Server** and verify that **Test & Save** is available in the editor.

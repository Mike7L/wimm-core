from pathlib import Path
import re
import unittest

ROOT = Path(__file__).parents[2]
SENDS = re.compile(r'\.(?:data|bytes|download)\((?:for|from):|\.(?:data|upload|download|webSocket)Task\(with:|\.upload\(for:')
# Requests to no model provider: the phone relay, a model file, Studio's own web server.
OTHERS = {
    'Sources/WimmNotificationService/NotificationService.swift',
    'Sources/WimmiOS/PhoneRelaySettings.swift',
    'Packages/WimmCore/Sources/WimmInfrastructure/Audio/TeraSpeech.swift',
    'Apps/WimmStudio/Sources/WimmStudio/Web/StudioWebLauncher.swift',
}
SENDER = 'Packages/WimmCore/Sources/WimmInfrastructure/LLM/LLMTransport+Sending.swift'


class ModelRequestTests(unittest.TestCase):
    def test_only_the_transport_opens_a_connection(self):
        """There private mode is asked last. Another sender would need its own check."""
        found = set()
        for folder in ('Sources', 'Packages/WimmCore/Sources', 'Apps/WimmStudio/Sources'):
            for path in (ROOT / folder).rglob('*.swift'):
                text = re.sub(r'(?:defaults|UserDefaults\.\w+)\.data\(', '', path.read_text())
                if SENDS.search(text):
                    found.add(path.relative_to(ROOT).as_posix())
        self.assertEqual(found, OTHERS | {SENDER})


if __name__ == '__main__':
    unittest.main()

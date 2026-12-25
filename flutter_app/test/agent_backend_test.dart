import 'package:flutter_test/flutter_test.dart';
import 'package:lxai_app/models/agent_backend.dart';

void main() {
  test('AgentBackends 识别已知后端会话与消息 id', () {
    expect(AgentBackends.isAgentSession('dsh:session-abc'), isTrue);
    expect(AgentBackends.isAgentSession('dsh:session-abc:seq1'), isTrue);
    expect(AgentBackends.isAgentSession('normal-uuid'), isFalse);
    expect(AgentBackends.backendOf('dsh:session-abc'), 'dsh');
    expect(AgentBackends.rawSessionId('dsh:session-abc'), 'session-abc');
    expect(
      AgentBackends.sessionIdFor(AgentBackends.dsh, 'session-abc'),
      'dsh:session-abc',
    );
    expect(AgentBackends.capabilitiesOf('dsh:session-abc').steer, isTrue);
    expect(AgentBackends.capabilitiesOf('normal-uuid').steer, isFalse);
    expect(AgentBackends.capabilitiesOf('dsh:session-abc').attachments, isTrue);
    expect(AgentBackends.supports('dsh:session-abc', (c) => c.attachments), isTrue);
    // 普通会话不归后端注册表管，沿用原有 UI 能力。
    expect(AgentBackends.supports('normal-uuid', (c) => c.attachments), isTrue);
    expect(AgentBackends.supports('normal-uuid', (c) => c.steer), isTrue);
  });
}

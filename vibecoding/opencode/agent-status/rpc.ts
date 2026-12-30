import { Rpc } from "@opencode/plugin/rpc"

export const AgentStatus = Rpc.define({
  id: "agent-status",
  methods: {
    presence: {
      input: {
        type: "object",
        properties: { id: { type: "string", minLength: 1, maxLength: 36 }, present: { type: "boolean" } },
        required: ["id", "present"],
        additionalProperties: false,
      },
      output: { type: "object", additionalProperties: false },
    },
  },
  events: {},
})

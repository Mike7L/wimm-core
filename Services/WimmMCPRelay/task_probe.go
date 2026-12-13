package main

import (
	"context"
	"encoding/json"
)

func canProbe(ctx context.Context, executor ToolExecutor) bool {
	_, phone := executor.(*phoneRelay)
	return phone && ctx.Value(probeAccess{}) == true
}

func probeTools() []map[string]any {
	return []map[string]any{
		{"name": "create_test_task", "description": "Только по явной просьбе создай на iPhone временное тестовое поручение «Проверить связь» и сообщи его номер. Каждый вызов создаёт новое поручение. Исполнитель не запускается.",
			"inputSchema": map[string]any{"type": "object", "properties": map[string]any{"fixture": map[string]any{"type": "string", "enum": []string{"ping"}}}, "required": []string{"fixture"}, "additionalProperties": false},
			"annotations": map[string]bool{"readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": false}},
		{"name": "get_test_task", "description": "Прочитай на iPhone проверочный код тестового поручения по номеру.",
			"inputSchema": map[string]any{"type": "object", "properties": map[string]any{"id": map[string]any{"type": "integer", "minimum": 100000, "maximum": 999999}}, "required": []string{"id"}, "additionalProperties": false},
			"annotations": readOnlyAnnotations()},
	}
}

func probeCall(name string, raw json.RawMessage) (ToolCall, bool) {
	var args map[string]json.RawMessage
	if json.Unmarshal(raw, &args) != nil || len(args) != 1 {
		return ToolCall{}, false
	}
	switch name {
	case "create_test_task":
		var fixture string
		if json.Unmarshal(args["fixture"], &fixture) != nil || fixture != "ping" {
			return ToolCall{}, false
		}
		return ToolCall{name, json.RawMessage(`{"fixture":"ping"}`)}, true
	case "get_test_task":
		var id int
		if json.Unmarshal(args["id"], &id) != nil || id < 100000 || id > 999999 {
			return ToolCall{}, false
		}
		data, _ := json.Marshal(map[string]int{"id": id})
		return ToolCall{name, data}, true
	}
	return ToolCall{}, false
}

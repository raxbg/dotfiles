package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"html"
	"log"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const subscribe = `{"subscribe":true}`

type Update struct {
	ID        string `json:"id"`
	State     string `json:"state"`
	Tooltip   string `json:"tooltip"`
	Workspace string `json:"workspace"`
	Host      string `json:"host,omitempty"`
	Todo      struct {
		Current int `json:"current"`
		Total   int `json:"total"`
	} `json:"todo"`
}

type Agent struct {
	Update
	connection net.Conn
	number     int
}

var (
	mu              sync.Mutex
	agents          = map[string]Agent{}
	peers           = map[net.Conn]chan Update{}
	nextAgent       = 1
	upstreamAddress = os.Getenv("AGENT_STATUS_UPSTREAM")
	hostname, _     = os.Hostname()
)

func emit() {
	if len(agents) == 0 {
		json.NewEncoder(os.Stdout).Encode(map[string]string{"text": `<span color="#94a3b8">○ agents: none</span>`, "tooltip": "Agent status"})
		return
	}

	items := make([]Agent, 0, len(agents))
	for _, agent := range agents {
		items = append(items, agent)
	}
	sort.Slice(items, func(i, j int) bool { return items[i].number < items[j].number })
	text := make([]string, 0, len(items))
	tooltips := make([]string, 0, len(items))
	for _, agent := range items {
		name := playfulName(agent.number)
		if agent.Host != "" && peers[agent.connection] != nil {
			name += " @ " + agent.Host
		}
		if agent.Workspace != "" {
			name += " · " + agent.Workspace
		}
		progress := ""
		if agent.Todo.Total > 0 {
			progress = fmt.Sprintf(" %d/%d", agent.Todo.Current, agent.Todo.Total)
		}
		if agent.State == "ready" {
			text = append(text, fmt.Sprintf(`<span color="#16a34a">✓ %s%s</span>`, html.EscapeString(name), progress))
		} else {
			text = append(text, fmt.Sprintf(`<span color="#d97706">● %s%s</span>`, html.EscapeString(name), progress))
		}
		if agent.Tooltip != "" {
			tooltips = append(tooltips, fmt.Sprintf("<b>%s</b>\n%s", html.EscapeString(name), agent.Tooltip))
		}
	}
	tooltip := "Agent status"
	if len(tooltips) > 0 {
		tooltip = strings.Join(tooltips, "\n\n")
	}
	json.NewEncoder(os.Stdout).Encode(map[string]string{"text": strings.Join(text, " "), "tooltip": tooltip})
}

func playfulName(number int) string {
	adjectives := [...]string{"Amber", "Cobalt", "Crimson", "Golden", "Indigo", "Jade", "Silver", "Violet"}
	animals := [...]string{"Fox", "Lynx", "Owl", "Raven", "Tiger", "Wolf"}
	index := number - 1
	name := adjectives[index%len(adjectives)] + " " + animals[(index%len(adjectives)+index/len(adjectives))%len(animals)]
	if index >= len(adjectives)*len(animals) {
		name += fmt.Sprintf(" %d", index/(len(adjectives)*len(animals))+1)
	}
	return name
}

func broadcast(source net.Conn, update Update) {
	for connection, updates := range peers {
		if connection == source {
			continue
		}
		select {
		case updates <- update:
		default:
			// A stalled peer must reconnect and get fresh state instead of blocking local status.
			connection.Close()
		}
	}
}

func syncPeer(connection net.Conn, done <-chan struct{}) {
	updates := make(chan Update, 128)
	mu.Lock()
	peers[connection] = updates
	current := make([]Update, 0, len(agents))
	for _, agent := range agents {
		if agent.connection != connection {
			current = append(current, agent.Update)
		}
	}
	mu.Unlock()

	go func() {
		defer connection.Close()
		encoder := json.NewEncoder(connection)
		send := func(update Update) error {
			connection.SetWriteDeadline(time.Now().Add(5 * time.Second))
			return encoder.Encode(update)
		}
		for _, update := range current {
			if err := send(update); err != nil {
				return
			}
		}
		for {
			select {
			case <-done:
				return
			case update := <-updates:
				if err := send(update); err != nil {
					return
				}
			}
		}
	}()
}

func handle(connection net.Conn, upstream bool) {
	done := make(chan struct{})
	defer func() {
		close(done)
		connection.Close()
		mu.Lock()
		delete(peers, connection)
		removed := false
		for id, agent := range agents {
			if agent.connection == connection {
				delete(agents, id)
				broadcast(connection, Update{ID: id, State: "gone"})
				removed = true
			}
		}
		if removed {
			emit()
		}
		mu.Unlock()
	}()

	scanner := bufio.NewScanner(connection)
	scanner.Buffer(make([]byte, 1024), 64*1024)
	_, tcp := connection.(*net.TCPConn)
	if tcp && !upstream {
		connection.SetReadDeadline(time.Now().Add(5 * time.Second))
	}
	peer := upstream
	if upstream {
		connection.SetDeadline(time.Now().Add(5 * time.Second))
		if _, err := fmt.Fprintln(connection, subscribe); err != nil || !scanner.Scan() || scanner.Text() != subscribe {
			return
		}
		connection.SetDeadline(time.Time{})
		syncPeer(connection, done)
	}

	canSubscribe := !upstream && upstreamAddress == ""
	for scanner.Scan() {
		if canSubscribe && scanner.Text() == subscribe {
			connection.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if _, err := fmt.Fprintln(connection, subscribe); err != nil {
				return
			}
			connection.SetReadDeadline(time.Time{})
			peer = true
			canSubscribe = false
			syncPeer(connection, done)
			continue
		}
		canSubscribe = false
		if tcp && !peer {
			return
		}

		var update Update
		if json.Unmarshal(scanner.Bytes(), &update) != nil {
			continue
		}
		update.ID = strings.TrimSpace(update.ID)
		if update.ID == "" || len(update.ID) > 200 || len(update.Tooltip) > 8000 || len(update.Workspace) > 200 || len(update.Host) > 255 || (update.State != "running" && update.State != "ready" && update.State != "gone") || update.Todo.Current < 0 || update.Todo.Total < update.Todo.Current {
			continue
		}
		if !peer {
			update.Host = hostname
		}
		mu.Lock()
		agent, exists := agents[update.ID]
		if update.State == "gone" {
			if exists && agent.connection == connection {
				delete(agents, update.ID)
				broadcast(connection, update)
			}
		} else {
			number := nextAgent
			if exists {
				number = agent.number
				if update.Workspace == "" {
					update.Workspace = agent.Workspace
				}
			} else {
				nextAgent++
			}
			agents[update.ID] = Agent{Update: update, connection: connection, number: number}
			broadcast(connection, update)
		}
		emit()
		mu.Unlock()
	}
}

func listen(address string) net.Listener {
	if address != "" {
		listener, err := net.Listen("tcp", address)
		if err != nil {
			log.Fatal(err)
		}
		return listener
	}

	runtime := os.Getenv("XDG_RUNTIME_DIR")
	if runtime == "" {
		log.Fatal("XDG_RUNTIME_DIR is required")
	}
	dir := filepath.Join(runtime, "waybar-agent-status")
	if err := os.MkdirAll(dir, 0700); err != nil {
		log.Fatal(err)
	}
	if err := os.Chmod(dir, 0700); err != nil {
		log.Fatal(err)
	}
	path := filepath.Join(dir, "socket")
	os.Remove(path)
	listener, err := net.Listen("unix", path)
	if err != nil {
		log.Fatal(err)
	}
	if err := os.Chmod(path, 0600); err != nil {
		log.Fatal(err)
	}
	return listener
}

func main() {
	address := flag.String("address", "", "TCP listen address for the hub (host:port); defaults to the local Unix socket")
	flag.Parse()
	listener := listen(*address)
	defer listener.Close()

	mu.Lock()
	emit()
	mu.Unlock()
	if upstreamAddress != "" {
		network := "unix"
		if _, _, err := net.SplitHostPort(upstreamAddress); err == nil && !filepath.IsAbs(upstreamAddress) {
			network = "tcp"
		}
		go func() {
			for {
				connection, err := net.DialTimeout(network, upstreamAddress, time.Second)
				if err == nil {
					handle(connection, true)
				}
				time.Sleep(time.Second)
			}
		}()
	}
	for {
		connection, err := listener.Accept()
		if err != nil {
			log.Print(err)
			continue
		}
		go handle(connection, false)
	}
}

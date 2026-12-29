// Configure your import map in config/importmap.rb. Read more: https://github.com/rails/importmap-rails
import "controllers/overlay_history"
import "@hotwired/turbo-rails"
import "controllers"
import LocalTime from "local-time"
LocalTime.start()

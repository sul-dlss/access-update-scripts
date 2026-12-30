#!/usr/bin/env ruby

require 'bundler'
Bundler.require(:default)

##
# A simple SlackBot to send messages to slack channels w/ useful information
# Simpl call SlackBot.new.message(text: 'Howdy Access Team! :moose:')
class SlackBot
  def message(channel: default_channel, as_user: true, text:)
    client.chat_postMessage(channel: channel, as_user: as_user, text: text)
  end

  private

  def default_channel
    ENV['SLACK_DEFAULT_CHANNEL'] || '#dlss-access-team'
  end

  def client
    @client ||= ::Slack::Web::Client.new(
      token: ENV['ACCESS_TEAM_SLACK_API_TOKEN']
    )
  end
end

# Allow the SlackBot to be called from the command line.
# Will join any arguments passed as a new line delimited message
# Example:
# ./slack_bot.rb "Hello Team!" "Hope all is well." Goodbye
#
# Only do this when the file is run directly: scripts that `require` it
# (e.g., git_hub_links.rb) have their own ARGV, which must not be posted.
SlackBot.new.message(text: ARGV.join("\n")) if __FILE__ == $PROGRAM_NAME && ARGV.any?
